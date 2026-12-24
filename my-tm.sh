#!/bin/dash
#
# my-tm -- swiss-army knife for Time Machine.
#
# One self-contained POSIX sh file.  BSD/macOS userland only: no GNU flags.
# Every per-item syscall is batched into one exec (see --help and the README);
# a loop that forks per item is a bug here.
#
# Design document: README.md next to this file.

set -u

## A LaunchDaemon starts with a near-empty environment: no HOME. Under set -u
## the first "$HOME" below then kills the script before it does anything --
## every job --install writes died that way ("HOME: unbound variable"). Take
## the home directory from the passwd entry, the same place login does, and
## export it for the tools my-tm runs. Should even that come back empty, the
## paths built on it degrade instead of the script crashing.
if [ -z "${HOME:-}" ]; then
	HOME=$(id -P 2>/dev/null | awk -F: '{print $9}')
	export HOME
fi

## Nothing my-tm creates is world-readable: its caches and logs describe what is
## in the backups. Files take group-read; the directory they sit in decides
## whether the group can reach them.
umask 027

## the command's name, never the source file's: my-tm.sh is deployed as my-tm,
## and --version and every hint must name what the user types
US="${0##*/}"
US="${US%.sh}"
## MY_TM_VERSION names the release these bytes are BASED on -- only a release
## commit sets it ('my-rollout release', which does not tag). SCRIPT_COMMIT is
## the commit this file was released from, written by the release (and by
## '--stamp-version'), so the ROOT-OWNED COPY the daemons run -- which has no
## git beside it -- can still say which commit it came from.
MY_TM_VERSION="0.9.3"
SCRIPT_COMMIT="90829d5"

## The first 12 hex of this file's own SHA-256: the value that identifies the
## bytes. my-tm is COPIED to its installed path, so this is what tells the
## checkout and the copy apart -- run --version on each and diff.
build_id() {
	_bi=$(shasum -a 256 "$0" 2>/dev/null | cut -c1-12)
	[ -n "$_bi" ] || _bi=$(cksum < "$0" 2>/dev/null | cut -d" " -f1)
	printf '%s' "${_bi:-unknown}"
}

## The file itself, symlinks resolved; logical directory first so /LINKS/...
## stays /LINKS/... instead of expanding to the physical target, falling back
## to cd -P when a relative symlink crosses a symlinked parent directory.
_self_file() {
	_sf_p=$0
	_sf_i=0
	while [ -L "$_sf_p" ] && [ "$_sf_i" -lt 40 ]; do
		_sf_t=$(readlink "$_sf_p") || break
		case "$_sf_t" in
			/*) _sf_p=$_sf_t ;;
			*)  _sf_p=$(dirname -- "$_sf_p")/$_sf_t ;;
		esac
		_sf_i=$(( _sf_i + 1 ))
	done
	_sf_d=$(cd "$(dirname -- "$_sf_p")" 2>/dev/null && pwd) ||
		_sf_d=$(cd -P "$(dirname -- "$_sf_p")" 2>/dev/null && pwd -P) ||
		{ abs_path "$_sf_p"; return 0; }
	[ "$_sf_d" = "/" ] && _sf_d=""
	printf '%s/%s\n' "$_sf_d" "$(basename -- "$_sf_p")"
}

## The directory holding the REAL file, symlinks resolved. /LINKS/bin/<tool> is
## a farm link into ANOTHER repo, so asking git from there answers about THAT
## repo -- and once it has a tag of its own, this tool would report a stranger's
## release as its own.
_self_dir() {
	_sd_f=$(_self_file)
	(cd -P "$(dirname -- "$_sd_f")" 2>/dev/null && pwd -P)
}

## The version line: MY_TM_VERSION, then how these bytes stand to that
## release, with the raw values the reading rests on.
##   my-tm 0.9.2 (b828568: the 0.9.2 release commit, build 1a2b3c4d5e6f)
##   my-tm 0.9.2+3 (b828568..a1b2c3d: 3 commit(s) past the 0.9.2 release, unreleased, build ..)
##   my-tm 0.9.2 (commit 4e60b0b, build ..)                a copy with no git
## The base is the RELEASE COMMIT -- the last commit that changed the
## MY_TM_VERSION line -- never the nearest tag: releases are not tagged, so a
## tag names an older release than the number. A copy with no git cannot
## count: it shows its stamp, SCRIPT_COMMIT.
version_string() {
	_vs_b=$(build_id)
	_vs_f=$(_self_file)
	_vs_g=$(_self_dir)
	_vs_r=""
	## git answers about WHERE this file sits, not about what it is: a copy in a
	## foreign repo (/LINKS/global holds the copies my-rollout promotes) would
	## read THAT repo's history. The stamped commit is the proof -- a repo
	## without it is not this tool's repo.
	if [ -z "$SCRIPT_COMMIT" ] \
	   || git -c safe.directory='*' -C "$_vs_g" cat-file -e "${SCRIPT_COMMIT}^{commit}" 2>/dev/null; then
		_vs_r=$(git -c safe.directory='*' -C "$_vs_g" log -n 1 --format=%h -G '^MY_TM_VERSION=' \
			-- "$(basename -- "$_vs_f")" 2>/dev/null)
	fi
	if [ -n "$_vs_r" ]; then
		_vs_h=$(git -c safe.directory='*' -C "$_vs_g" rev-parse --short HEAD 2>/dev/null)
		## only the commits that touch this tool's folder: in a shared repo
		## (/LINKS/src) the siblings' commits are not this tool's
		_vs_n=$(git -c safe.directory='*' -C "$_vs_g" rev-list --count "$_vs_r..HEAD" -- . 2>/dev/null)
		if [ "$_vs_n" = 0 ]; then
			printf '%s %s (%s: the %s release commit, build %s)\n' "$US" "$MY_TM_VERSION" "$_vs_r" "$MY_TM_VERSION" "$_vs_b"
		else
			printf '%s %s+%s (%s..%s: %s commit(s) past the %s release, unreleased, build %s)\n' \
				"$US" "$MY_TM_VERSION" "$_vs_n" "$_vs_r" "$_vs_h" "$_vs_n" "$MY_TM_VERSION" "$_vs_b"
		fi
	elif [ -n "$SCRIPT_COMMIT" ]; then
		printf '%s %s (commit %s, build %s)\n' "$US" "$MY_TM_VERSION" "$SCRIPT_COMMIT" "$_vs_b"
	else
		printf '%s %s (build %s, unstamped)\n' "$US" "$MY_TM_VERSION" "$_vs_b"
	fi
}

## Record HEAD in this file, then AMEND the commit it belongs to. Run it after
## committing and BEFORE pushing -- the amend rewrites the commit. The stamped
## sha lags HEAD by one, which is expected.
cmd_stamp_version() {
	_sv_dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd) || err "stamp-version: cannot resolve my own directory"
	_sv_self="$_sv_dir/$(basename "$0")"
	git -C "$_sv_dir" rev-parse --git-dir >/dev/null 2>&1 || err "stamp-version: not a git checkout"
	_sv_sha=$(git -C "$_sv_dir" rev-parse --short HEAD 2>/dev/null)
	[ -n "$_sv_sha" ] || err "stamp-version: no commit to stamp from"
	if git -C "$_sv_dir" rev-parse -q verify '@{upstream}' >/dev/null 2>&1 \
	   && git -C "$_sv_dir" merge-base --is-ancestor HEAD '@{upstream}' 2>/dev/null; then
		err "stamp-version: HEAD $_sv_sha is already pushed -- amending it would rewrite published history. Commit, stamp, THEN push"
	fi
	## The repo may be SHARED -- other sessions commit here too -- and an amend
	## rewrites whatever HEAD happens to be. Stamp only the commit that carries
	## THIS file: if HEAD does not touch it, HEAD is somebody else's work.
	[ -n "$(git -C "$_sv_dir" show --name-only --format= HEAD -- "$(basename "$0")" 2>/dev/null)" ] \
	   || err "stamp-version: HEAD does not touch this file -- it is not this file's commit (commit it first; in a shared repo the amend would rewrite someone else's)."
	_sv_staged=$(git -C "$_sv_dir" diff --cached --name-only 2>/dev/null)
	[ -z "$_sv_staged" ] || err "stamp-version: something is staged -- the amend would fold it in: $_sv_staged"
	git -C "$_sv_dir" diff --quiet -- "$(basename "$0")" 2>/dev/null \
		|| err "stamp-version: this script has uncommitted edits -- commit them first"
	_sv_tmp=$(tmp_file stamp) || err "stamp-version: cannot make its temp file"
	cp -p "$_sv_self" "$_sv_tmp" 2>/dev/null
	sed -e "s|^SCRIPT_COMMIT=.*|SCRIPT_COMMIT=\"$_sv_sha\"|" "$_sv_self" > "$_sv_tmp" \
		|| { rm -f "$_sv_tmp"; err "stamp-version: could not rewrite the stamp"; }
	grep -q "^SCRIPT_COMMIT=\"$_sv_sha\"\$" "$_sv_tmp" \
		|| { rm -f "$_sv_tmp"; err "stamp-version: the rewritten file carries no stamp -- refusing to install it"; }
	mv -f "$_sv_tmp" "$_sv_self" || { rm -f "$_sv_tmp"; err "stamp-version: could not install the stamped file"; }
	git -C "$_sv_dir" add -- "$(basename "$0")" || err "stamp-version: git add failed"
	git -C "$_sv_dir" commit -q --amend --no-edit || err "stamp-version: git amend failed"
	printf 'stamped SCRIPT_COMMIT=%s -- HEAD is now %s\n' \
		"$_sv_sha" "$(git -C "$_sv_dir" rev-parse --short HEAD)"
	printf '  > the stamped sha lags HEAD by one: amending changes it.\n'
}

err() {
	printf ' !!! %s\n' "$1" >&2
	exit "${2:-1}"
}

# sh: 0 not there, 1 there ([ -r ] it: unreadable is the error), 2 cannot tell
site_absent() {
	_sa_p=$1
	[ -e "$_sa_p" ] && return 1
	[ -L "$_sa_p" ] && return 2
	while :; do
		_sa_d=$(dirname -- "$_sa_p")
		[ "$_sa_d" = "$_sa_p" ] && return 0
		if [ -e "$_sa_d" ] || [ -L "$_sa_d" ]; then
			[ -d "$_sa_d" ] && [ -x "$_sa_d" ] && return 0
			return 2
		fi
		_sa_p=$_sa_d
	done
}

## The site's values for every tool, from SITE_CONF -- the one site path my-tm
## knows -- read before the defaults below, which build on its bases, and before
## any config: DATA_BASE_DIR and LOG_BASE_DIR, the directory a config is
## searched in (CONFIG_SEARCH_DIR) and the one a config is offered in
## (CONFIG_OFFER_DIR, with CONFIG_OFFER_NOTE beside it). The neutral values
## first, so an exported variable never takes their place; then the file, plain
## KEY="value" lines, when it is there. A variable only so the suite can point
## it at a scratch file.
SITE_CONF="/LINKS/default/site.conf"
read_site() {
	DATA_BASE_DIR="/var/db"; LOG_BASE_DIR="/var/log"
	CONFIG_SEARCH_DIR=""; CONFIG_OFFER_DIR=""; CONFIG_OFFER_NOTE=""
	_rs_rc=0; site_absent "$SITE_CONF" || _rs_rc=$?
	[ "$_rs_rc" = 0 ] && return 0
	## there but unreadable: an error, never the neutral values -- they would
	## keep this user's state apart from everyone else's
	[ "$_rs_rc" = 2 ] && err "cannot tell whether $SITE_CONF is there -- a link to nothing, or a folder on the way $(id -un) cannot search"
	[ -r "$SITE_CONF" ] || err "cannot read $SITE_CONF -- the site's directories for every tool; its group must include $(id -un)"
	# shellcheck source=/dev/null
	. "$SITE_CONF" || err "$SITE_CONF failed to load"
}
read_site

#############################################################################
## DEFAULTS -- all neutral.  Site values belong in the config file, never here.
## The directories hang off the site's bases (read_site): the shared state at
## $DATA_BASE_DIR/my-tm, each user's under $DATA_BASE_DIR/<user>/my-tm.
#############################################################################

AUTO_MOUNT_DESTINATIONS=1
DEFAULT_CMD="status"
TM_GROUP=""
CACHE_DIR="$DATA_BASE_DIR/my-tm"
CACHE_MODE=0750
CACHE_DIR_USER="$DATA_BASE_DIR/$(id -un)/my-tm"
LOG_DIR="$LOG_BASE_DIR/$(id -un)/my-tm"
FIRMLINK="/tm"
MOUNT_ROOT="$DATA_BASE_DIR/my-tm/mount"
## Where --install copies the config it was given, when a plain run would find
## none. Only that: where a plain run LOOKS is config_search_paths.
SITE_CONF_DIR="/usr/local/etc"
NOTIFY_MOUNT_WARN=1
CACHE_TTL=3600
USAGE_SAMPLE_INTERVAL=21600
IMAGE_GRACE=600
ATTACH_SECONDS_PER_TB_HDD=38
ATTACH_SECONDS_PER_TB_SSD=8
ATTACH_QUIET="6s"
ATTACH_POLL="2s"
ATTACH_LOCK_ORPHAN="20s"
ATTACH_LOCK_MAX_WAIT="30m"
IMAGE_SCAN_TTL=300
INDEX_BASELINES="newest oldest"
INDEX_INC_MAX=16
INDEX_BACKUP_POLL="5m"
INDEX_BACKUP_MAX_WAIT="none"
SHADOW_SSH_INDEX_FILES=1
SSH_CONNECT_TIMEOUT=3
SSH_RUN_TIMEOUT="10m"
REMOTE_INSTALL_DIR_DEFAULT="/usr/local/sbin"
REMOTE_MY_TM_PATHS="/usr/local/sbin/my-tm /sbin/my-tm"
AUTO_INDEX_TM_BACKUP_DISKS=0
# shellcheck disable=SC2034  # read through loc_param, which builds its name
INDEX_INTERVAL_DEFAULT="1d"
ID_LEN=6
## per-location parameters: NAME_DEFAULT here; NAME for one location in a
## config's set_location_parameters() (see loc_param)
THIN_POLICY_TO_KEEP_DEFAULT="24h:hourly 7d:daily 4w:weekly 2y:monthly"
HEALTH_INTERVAL="1d"
HEALTH_JOB="local.my-tm.health-check"
HEALTH_LOCATIONS="LOCAL"
HEALTH_VERIFY=""
HEALTH_WATCH_PATHS=""
# shellcheck disable=SC2034  # read through loc_param, which builds its name
HEALTH_MAX_AGE_DEFAULT="48h"
HEALTH_MIN_FREE_PCT=10
HEALTH_MAX_INTERRUPTED=2
HEALTH_DRIFT_FACTOR=5
INTERRUPTED_AFTER="1h"
HEADLESS_NOTIFY_HEALTH_WARNINGS=1
MAINT_JOB="local.my-tm.maintenance"
MAINT_INTERVAL=120
FS_SNAP_INTERVAL=""
FS_SNAP_KEEP_H=24
FS_SNAP_MAX=48
BACKUP_JOB="local.my-tm.backup"
BACKUP_SETS=""
# shellcheck disable=SC2034  # read through backup_param, which builds its name
BACKUP_SCHEDULE_DEFAULT="on-boot"
# shellcheck disable=SC2034  # read through backup_param, which builds its name
BACKUP_ENGINE_DEFAULT="timemachine"
# shellcheck disable=SC2034  # read through backup_param, which builds its name
BACKUP_TARGET_DEFAULT=""
# shellcheck disable=SC2034  # read through backup_param, which builds its name
PRE_BACKUP_CMD_DEFAULT=""
# shellcheck disable=SC2034  # read through backup_param, which builds its name
POST_BACKUP_CMD_DEFAULT=""
BACKUP_VOLUME=""
CCC_CLI="/Applications/Carbon Copy Cloner.app/Contents/MacOS/ccc"
POST_BACKUP_DEFAULT="eject"
NOTIFY_CMD=""
NO_EJECT_FLAGFILE="$DATA_BASE_DIR/my-tm/no-eject"
LOCKFILE="$DATA_BASE_DIR/my-tm/backup.lock"
LAST_BACKUP_RECORD="$DATA_BASE_DIR/my-tm/last-backup"
TRIGGER_MIN_AGE="1d"
NOTIFY_BEGIN=0
NOTIFY_END=1
EJECT_RETRIES=10
EJECT_WAIT=5
LSOF_TIMEOUT=10
JOBS_RUN_WITH_FULL_DISK_ACCESS=0
JOBS_LAUNCHER="/Library/PrivilegedHelperTools/my-fda-my-tm"
FDA_CMD="my-fda"
LITTLE_SNITCH="my-little-snitch"
MY_LOAD="/LINKS/bin/my-load"

## how long a mount made on the way into a command lives if the command dies
## without cleaning up.  Not user-tunable: it is a leak-reaper, not a policy.
TRANSIENT_TTL=900

## how many snapshots lookup holds mounted at once.  Bounded on purpose: each
## mount pins its snapshot against thinning, and releasing one is not free.
LOOKUP_CHUNK=16

## Version-store generation.  Snapshots are immutable, so a recorded stat is
## a permanent fact -- but only if my-tm looked in the RIGHT PLACE. A bug in
## path resolution once recorded "absent" for files that were plainly there,
## and "permanent fact" then means "permanently wrong". Bump this whenever
## anything about how a path inside a snapshot is resolved -- or how a failed
## read is told from an absent file -- changes: rows from an older generation
## are discarded rather than trusted. (3: a failed stat was stored as absent.)
VS_GENERATION=3

#############################################################################
## RUNTIME STATE (never in the config)
#############################################################################

VRB=0; DBG=0; DEEPDBG=0; DBG_PATH=""
JSON=0; OPT_ALL=0; LIMIT=""; FORCE=0; SRC=""; OPT_CACHED=0
CONFIG_FILE=""; CONFIG_SOURCED=""
EXIT_RC=0
## set by the daemons only.  A background job may read what is already
## there; it may not SPIN A DISK UP to look, which is the whole point of
## having put it to sleep after the backup.
BACKGROUND_JOB=0
## The mount table, read from this file instead of `mount` when set. Only the
## suite sets it, the way it sets FDA_PROBE.
MOUNT_TABLE_FILE=""
## Data volume used bytes override for tests (empty asks `df -k /System/Volumes/Data`).
DATA_VOL_USED_BYTES=""
## The program the job plists run: the launcher when the jobs have Full Disk
## Access, otherwise my-tm itself. Set by --install; empty means my-tm.
JOB_PROGRAM=""
## --cpu-budget was given (the jobs' plists carry it), and this run's
## arguments without it, each single-quoted for eval: what cpu_budget_enter
## hands my-load to start.
CPU_BUDGET=0; CPU_BUDGET_ARGV=""
## Where launchd reads its system jobs. Not a config key -- it is where macOS
## looks -- and only the suite points it elsewhere, the way it sets
## MOUNT_TABLE_FILE.
JOBS_DIR="/Library/LaunchDaemons"
## Mountpoints to release when this run ends.  A FILE, not a variable: every
## caller reaches transient_snapshot through $(...), which is a subshell, and a
## variable set there dies with it -- leaving the snapshot mounted, which is
## exactly what blocks Time Machine's thinning.
## Every per-run file lives in ONE private directory, made by mktemp -d so its
## name cannot be guessed and nothing can have been planted there. These files
## used to sit at /tmp/.my-tm.<what>.$$ -- a name anyone can predict -- and a
## root run both appends to them AND acts on what they list at exit (unmount,
## detach). A symlink or a pre-filled file at that name let any local user
## point a root run at a write, an unmount or a detach of their choosing.
## No trailing slash: macOS sets TMPDIR to .../T/, and "$TMPDIR/my-tm.run.X"
## would then hold a // that every path built from RUN_DIR carries along --
## until it meets the same path with the // collapsed, and the two no longer
## compare equal.
RUN_TMPDIR=${TMPDIR:-/tmp}; RUN_TMPDIR=${RUN_TMPDIR%/}
## RUN_DIR itself is made further down, right AFTER the exit traps are armed:
## a directory created before its cleanup handler exists is one an interrupt
## leaves behind, and the whole file is sourced in between.
## per-run caches of answers that do not change during a run (the location
## list, whether a host answers). The suite turns them off, because its tests
## rewrite locations.tsv directly between calls; one test turns them back on.
RUN_CACHE=1

## This run's temp files and directories: INSIDE RUN_DIR, so the one cleanup
## that removes it takes every one of them along. Each call used to name /tmp
## itself, and then an interrupted run left them there: 25 of them in horse's
## /tmp on 2026-10-28, from five different steps (12 att, 9 rm, 2 rsn -- one a
## 4.4 MB .err -- a test directory and a disk), the oldest two days old. TAG
## names the step that made it, so even what a kill -9 leaves (no trap catches
## that) says where it came from.
## A file the run HANDS ON is not one of these: open fetches a remote file
## for an application to open after my-tm has exited.
tmp_file() { mktemp "$RUN_DIR/$1.XXXXXX"; }     # <tag>
tmp_dir()  { mktemp -d "$RUN_DIR/$1.XXXXXX"; }  # <tag>

## ...and the one exception, for a file the run HANDS ON: open fetches a
## remote file for an application to open after my-tm has exited, so RUN_DIR
## would take it away at exactly the wrong moment. NOTHING removes this one --
## that is the point -- so it is said out loud when it is made.
## A directory from mktemp, not a name built from the file's own: it used to
## write "$TMPDIR/<the file's name>", which anyone can predict, and with TMPDIR
## unset -- a root cron job, a LaunchDaemon -- that is /tmp/<name>, where a
## planted symlink has a root run write wherever it points.
tmp_kept_dir() { mktemp -d "$RUN_TMPDIR/my-tm.$1.XXXXXX"; }   # <tag>

#############################################################################
## OUTPUT
##   >>>  major step        >>   medium        >    minor detail
##   ~~~  debug             ~    fine debug (-DD)
#############################################################################

## Colour is decided before the first helper that uses it. Empty strings when
## nothing will render them, so every printf below is unaffected.
C_RED=""; C_YEL=""; C_OFF=""

## Progress and diagnostics go to STDERR; results go to stdout.
##
## Not cosmetic: snap_mount and image_attach are called inside $(...) to capture
## the path they produce, so anything they print on stdout is captured INTO that
## path. Under -V that silently corrupted every mountpoint my-tm handled.
msg()   { printf ' >>> %s\n' "$*" >&2; }
med()   { printf '  >> %s\n' "$*" >&2; }
minor() { printf '    > %s\n' "$*" >&2; }
warn()  { printf ' !!! %s%s%s\n' "$C_YEL" "$*" "$C_OFF" >&2; }
note()  { printf ' --> %s\n' "$*"; }

## Colour, and ONLY where something will render it. A LaunchDaemon's stdout is
## a log file and its stderr another, so escape codes written there are noise
## every later reader has to strip -- and --install is mostly run from a job.
## Both streams are checked because todo() writes to stdout and warn() to
## stderr; NO_COLOR is honoured (no-color.org).
if [ -t 1 ] && [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
	C_RED=$(printf '\033[1;31m'); C_YEL=$(printf '\033[1;33m')
	C_OFF=$(printf '\033[0m')
else
	C_RED=""; C_YEL=""; C_OFF=""
fi

## A step no command can take for you: it needs a human, at a GUI, on THIS
## machine. Red because it arrives at the end of a wall of confirmations that
## all say something went right, and prefixed because that is what makes it
## findable afterwards -- in a log with no colour left, `grep "ATTENTION TODO"`
## still finds every one.
todo()  { printf ' --> %sATTENTION TODO: %s%s\n' "$C_RED" "$*" "$C_OFF"; }

dbg() {
	[ "$DBG" = "1" ] || return 0
	printf ' ~~~ %s\n' "$*" >&2
	[ -n "$DBG_PATH" ] && printf '%s %s\n' "$(date '+%Y-%m-%d_%H%M.%S')" "$*" >>"$DBG_PATH"
	return 0
}

dbg2() {
	[ "$DEEPDBG" = "1" ] || return 0
	printf '   ~ %s\n' "$*" >&2
	return 0
}

## run_traced CMD...  -- echo it under -V, then execute it.  The echoed line and the
## executed line come from the same argv, so they can never drift.
run_traced() {
	[ "$VRB" = "1" ] && printf ' >>> %s\n' "$*" >&2
	"$@"
}

## same, but for a command whose output is captured: caller does the exec.
run_echo() {
	[ "$VRB" = "1" ] && printf ' >>> %s\n' "$*" >&2
	return 0
}

## a `    > ` explanation belonging to the command echoed just above
why() {
	[ "$VRB" = "1" ] || return 0
	printf '    > %s\n' "$*" >&2
	return 0
}

#############################################################################
## CONFIG
#############################################################################

_default_config_content() {
	cat <<'_CFG_EOF'
#!/bin/sh
# my-tm configuration.  Plain shell, sourced at startup.
#
# Search order (first existing wins):
#   $MY_TM_CONFIG · --config <FILE> · $CONFIG_SEARCH_DIR/my-tm.conf (or the
#   bare $CONFIG_SEARCH_DIR/my-tm) · ~/.my-tm.conf · /etc/my-tm.conf
#   · /usr/local/etc/my-tm.conf
# CONFIG_SEARCH_DIR, DATA_BASE_DIR and LOG_BASE_DIR come from the site file,
# /LINKS/default/site.conf, read before this one; without it there is no
# search directory, and the bases are /var/db and /var/log.
# When both a shared and a host-specific file sit in the search directory, the
# host-specific one is my-tm.conf and the shared one is my-tm.conf.GLOBAL;
# my-tm sources .GLOBAL first, then my-tm.conf on top.

# Locations live in $CACHE_DIR/locations.tsv, maintained by add / forget --
# not in this file.
AUTO_MOUNT_DESTINATIONS=1       # a destination that is attached but not
                                # mounted is invisible to every read; mount
                                # it, use it, and put it back as it was
DEFAULT_CMD="status"            # what a bare `my-tm` runs; params allowed
TM_GROUP=""                     # group with read access to the shared cache;
                                # "" = the invoking user's primary group
CACHE_DIR="$DATA_BASE_DIR/my-tm"; CACHE_MODE=0750   # shared: root writes
CACHE_DIR_USER="$DATA_BASE_DIR/$(id -un)/my-tm"     # this user's own
LOG_DIR="$LOG_BASE_DIR/$(id -un)/my-tm"
FIRMLINK="/tm"                  # /etc/synthetic.conf entry made by --install
MOUNT_ROOT="$DATA_BASE_DIR/my-tm/mount"
SITE_CONF_DIR="/usr/local/etc"  # where --install copies my-tm.conf when a
                                # plain run would find none
NOTIFY_MOUNT_WARN=1             # also notify when a mount TTL looks unsafe
CACHE_TTL=3600                  # s; older -> rescan mounted locations
USAGE_SAMPLE_INTERVAL=21600     # s; a slow heartbeat for store-size drift that
                                # no snapshot change explains. Samples are taken
                                # on backup EVENTS, not on this clock
IMAGE_SCAN_TTL=300              # s to cache the scan for this Mac's own
                                # sparsebundles on attached disks
INDEX_BASELINES="newest oldest" # snapshots index walks when none are named
INDEX_INC_MAX=16                # consolidate the increments once there are
                                # this many
INDEX_BACKUP_POLL="5m"          # how often index --all looks at a running
                                # Time Machine backup it is waiting for, and
                                # the cadence of the lines saying it still is
INDEX_BACKUP_MAX_WAIT="none"    # a duration, or none: how long index --all
                                # waits for a backup before giving up. A backup
                                # that runs for hours is the normal case, not a
                                # stuck process, so the default waits it out and
                                # Ctrl-C is the bound. Anything that is not a
                                # duration is read as none
SHADOW_SSH_INDEX_FILES=1        # keep a shadow copy of an ssh location's index
                                # here as well, so find answers while that
                                # host is offline. The index itself lives on the
                                # host that holds the disk, and is built there
SSH_CONNECT_TIMEOUT=3           # s to wait for an ssh host before calling it
                                # unreachable; a host that is off must not make
                                # a command hang
SSH_RUN_TIMEOUT="10m"           # ...and how long one remote command may RUN
                                # before this side gives up on it. The timeout
                                # above bounds the CONNECTION only: a my-tm
                                # that looped on the far side kept it perfectly
                                # healthy while a status here waited with it.
                                # Generous on purpose -- a remote ls that has
                                # to attach a 4 T sparsebundle measured 2m46s.
                                # 0 = no bound (what an index or a cat
                                # over ssh runs with: those are hours of work,
                                # not an unanswered question)
REMOTE_INSTALL_DIR_DEFAULT="/usr/local/sbin"   # where --install <HOST> puts
                                # my-tm on a host that has no directory recorded
                                # for it yet. It must be writable by ROOT ONLY:
                                # a LaunchDaemon runs it as root, so anyone who
                                # can write there can run anything as root.
                                # /usr/local/sbin is group-writable on many Macs
                                # (Homebrew), and --install refuses it when so.
                                # locations.tsv's 3rd field wins per location
REMOTE_MY_TM_PATHS="/usr/local/sbin/my-tm /sbin/my-tm"   # where my-tm may
                                # ALREADY be on a host, checked in order before
                                # --install <HOST> copies one in. A copy found
                                # is used, never replaced: a second copy would
                                # shadow the one that host keeps current itself
AUTO_INDEX_TM_BACKUP_DISKS=0    # 1: Time Machine backups on a disk connected to
                                # this Mac (internal or external, a sparsebundle
                                # stored on one included) are indexed without
                                # index. Never local snapshots, never ssh
                                # locations -- their host's own config decides.
                                # index / no-index per location win over it
INDEX_INTERVAL_DEFAULT="1d"     # how often an opted-in location is re-indexed
                                # when Time Machine has no schedule of its own.
                                # With AutoBackup on, a finished run is the
                                # trigger instead and this is not consulted
IMAGE_GRACE=600                 # s an attached sparsebundle stays attached after
                                # its last use; attaching one costs minutes, so
                                # back-to-back commands reuse it
ATTACH_SECONDS_PER_TB_HDD=38    # what attaching a sparsebundle costs per TB of
                                # bands, used to estimate the wait BEFORE it is
                                # over. Measured: 4.2T attached in 157s on a
                                # spinning SATA disk -- a rotating disk seeks
                                # for every piece of APFS metadata in the image,
                                # which is why the SIZE of the store decides it
ATTACH_SECONDS_PER_TB_SSD=8     # the same for an SSD -- NOT measured here, a
                                # starting point. Either way, once an image has
                                # been attached once, its own measured time is
                                # used instead of these
ATTACH_QUIET="6s"               # an attach says nothing for this long: most
                                # finish inside it, and a line about a wait
                                # that is already over is noise. Past it, the
                                # attach reports what it is doing -- and so
                                # does a run waiting for another run's attach
ATTACH_POLL="2s"                # how often an attach in flight is looked at:
                                # the granularity of those lines, and of
                                # noticing that the other run has finished
ATTACH_LOCK_ORPHAN="20s"        # one attach per image: a second run waits for
                                # the first. This long without the holder's pid
                                # in the lock and the lock is taken over -- a
                                # run that died between making it and writing
                                # its pid. Shorter than one attach, longer than
                                # the moment between those two writes
ATTACH_LOCK_MAX_WAIT="30m"      # waiting longer than this for another run's
                                # attach is an error, not patience
ID_LEN=6
# --- retention ---
THIN_POLICY_TO_KEEP_DEFAULT="24h:hourly 7d:daily 4w:weekly 2y:monthly"
                                # what thin keeps; for one location set
                                # THIN_POLICY_TO_KEEP in set_location_parameters
# --- health ---
HEALTH_INTERVAL="1d"            # "" / 0 / false -> no daemon installed
HEALTH_JOB="local.my-tm.health-check"
HEALTH_LOCATIONS="LOCAL"        # ON-THIS-DISK | LOCAL | ALL | handles | paths
HEALTH_VERIFY=""                # "" = off; else a list of paths, one per line
HEALTH_WATCH_PATHS=""           # paths that MUST be covered by a backup
HEALTH_MAX_AGE_DEFAULT="48h"    # a newer backup is expected within this: <N>s|m|h|d;
                                # 0 = no age expected (the age is only shown)
HEALTH_MIN_FREE_PCT=10
HEALTH_MAX_INTERRUPTED=2; HEALTH_DRIFT_FACTOR=5
INTERRUPTED_AFTER="1h"          # a backup into an image that Time Machine still
                                # calls Running, with nothing written for this
                                # long, is shown "interrupted ?": <N>m|h|d
HEADLESS_NOTIFY_HEALTH_WARNINGS=1   # a health nobody is watching notifies on
                                    # warnings too, not only on failures. 0:
                                    # failures only. A run in a terminal never
                                    # notifies -- you are already reading it
# --- jobs installed by --install ---
MAINT_JOB="local.my-tm.maintenance"   # mount sweep + /tm refresh + local snaps
MAINT_INTERVAL=120              # s between maintenance runs
FS_SNAP_INTERVAL=""             # "" = off. <N>m or <N>h, 1 minute .. 1 day.
                                # A short interval is a safety-net undo;
                                # cheap (metadata only), but PURGEABLE -- macOS
                                # deletes them under pressure. Not an archive.
FS_SNAP_KEEP_H=24               # h; matches macOS's own ~24h rotation
FS_SNAP_MAX=48                  # cap for high-frequency intervals
BACKUP_JOB="local.my-tm.backup"
BACKUP_SETS=""                  # extra backup sets, by name, space separated.
                                # "timemachine" is always there and needs no
                                # line here; a set may NOT be named after an
                                # engine, because the two are one key space.
BACKUP_SCHEDULE_DEFAULT="on-boot"   # on-boot | <N>s|m|h | HH:MM | Mon HH:MM ...
BACKUP_ENGINE_DEFAULT="timemachine" # what runs the backup
BACKUP_TARGET_DEFAULT=""        # what it backs up to; the engine reads it.
                                # timemachine: the destination volume, ""
                                # = ask tmutil destinationinfo
PRE_BACKUP_CMD_DEFAULT=""       # run before it, while the disk is mounted
POST_BACKUP_CMD_DEFAULT=""      # run after it, BEFORE POST_BACKUP parks
                                # the disk -- a command that wants the disk
                                # needs it still mounted
#
# Per set, the same way per-location parameters are set.  Asked TWICE:
# first with the ENGINE name, then with the SET name, so the set wins over
# the engine and the engine over the defaults above.
#set_backup_parameters() {
#	case "$1" in
#		timemachine) POST_BACKUP_CMD="" ;;
#		ccc)         POST_BACKUP_CMD="" ;;
#		nightly)     BACKUP_ENGINE="ccc"
#		             BACKUP_TARGET="CCC Backup Task@bkp-ccc"
#		             BACKUP_SCHEDULE="03:00" ;;
#	esac
#}
JOBS_RUN_WITH_FULL_DISK_ACCESS=0 # 1: the jobs run my-tm through JOBS_LAUNCHER,
                                # which holds Full Disk Access once it is added in
                                # System Settings > Privacy & Security > Full Disk
                                # Access. --install has FDA_CMD create it, and
                                # without FDA_CMD drops this to 0 for its run. The
                                # jobs need the access to look inside network
                                # volumes and for HEALTH_VERIFY checksums.
JOBS_LAUNCHER="/Library/PrivilegedHelperTools/my-fda-my-tm"  # my-fda's my-fda-<NAME>
FDA_CMD="my-fda"                # creates the launcher (`<FDA_CMD> create my-tm
                                # <my-tm>`) and grants it Full Disk Access: --install
                                # runs `<FDA_CMD> add` when someone is at the
                                # terminal, else it prints the step
LITTLE_SNITCH="my-little-snitch" # writes the Little Snitch rules the jobs need
                                # (macOS): they reach the ssh locations as root,
                                # with nobody at the screen to answer an alert.
                                # --install shows them, writes the missing ones
                                # on go: any program via ssh, any host, each port
                                # `ssh -G <host>` gives, owner system. "" or not
                                # found = none checked or written
MY_LOAD="/LINKS/bin/my-load"    # whose CPU budget the jobs wait in (absolute:
                                # launchd's PATH lacks /LINKS/bin). --install
                                # writes each job with --cpu-budget, which starts
                                # it as `<MY_LOAD> run --cores 0 --priority 9
                                # "my-tm <args>" -- my-tm <args>`: it waits only
                                # while the budget is overrun or a run of
                                # priority 9+ is ahead. "" = no budget, the jobs
                                # start at once
# --- backup control ---
BACKUP_VOLUME=""                # "" = ask tmutil which destination this is.
                                # Resolved ONCE at startup; the pre-backup
                                # mount, POST_BACKUP and the quiet rule all
                                # use that one value. More than one tmutil
                                # destination = refuse and ask, not guess.
POST_BACKUP_DEFAULT="eject"     # what happens when a backup finishes:
                                #   none     leave it mounted
                                #   unmount  diskutil unmountDisk -- the device
                                #            stays on the bus and the enclosure
                                #            spins it down on its own timer
                                #   eject    diskutil eject -- parks the drive
                                #            at once. Quietest and least
                                #            runtime, but some USB bridges then
                                #            need a replug. Test yours before
                                #            trusting it to an unattended job.
# --- per location ---
# THIN_POLICY_TO_KEEP, POST_BACKUP and HEALTH_MAX_AGE can be set for one
# location; a location not named keeps each _DEFAULT. The site's config and the
# host's may both define this function: the site's runs first, the host's last.
#set_location_parameters() {
#	case "$LOCATION" in
#		horse)      POST_BACKUP="unmount" ;;
#		horse@ada)  HEALTH_MAX_AGE="0" ;;
#	esac
#}
CCC_CLI="/Applications/Carbon Copy Cloner.app/Contents/MacOS/ccc"
                                # the ccc engine's command line tool
NOTIFY_CMD=""                   # optional external notifier; empty = osascript
NO_EJECT_FLAGFILE="$DATA_BASE_DIR/my-tm/no-eject"
LOCKFILE="$DATA_BASE_DIR/my-tm/backup.lock"
LAST_BACKUP_RECORD="$DATA_BASE_DIR/my-tm/last-backup"  # <this>.<SET>: when that
                                # set's backup last finished; `backup` writes it
                                # on success only
TRIGGER_MIN_AGE="1d"            # `trigger` asks for no backup while the set's
                                # last finished one is younger than this:
                                # <N>s|m|h|d; 0 = no limit
NOTIFY_BEGIN=0; NOTIFY_END=1
EJECT_RETRIES=10; EJECT_WAIT=5
LSOF_TIMEOUT=10                 # s the mount sweep waits for lsof. lsof walks
                                # EVERY mount, so one unresponsive filesystem
                                # wedges it beyond the reach of any signal; past
                                # this the sweep calls every candidate BUSY and
                                # releases nothing, rather than hanging a daemon.
_CFG_EOF
}

## Where a plain run looks for a config, in order: the site's search directory
## (CONFIG_SEARCH_DIR, from read_site) when there is one, then ~, /etc and
## /usr/local/etc. In the search directory BOTH spellings count: a site's
## config directory may hold some names with a .conf suffix and some without,
## so knowing only one of them ignores a file sitting right there.
config_search_paths() {
	[ -z "$CONFIG_SEARCH_DIR" ] || printf '%s\n' "$CONFIG_SEARCH_DIR/my-tm.conf" "$CONFIG_SEARCH_DIR/my-tm"
	printf '%s\n' "$HOME/.my-tm.conf" /etc/my-tm.conf /usr/local/etc/my-tm.conf
}

## Where to OFFER writing one, most common place first: the site's offer
## directory -- only where the site's search directory is searched, which a
## file there reaches as CONFIG_OFFER_NOTE says; never the search directory
## itself -- then the system one, then the user's. That is NOT the search
## order ($HOME is searched before /etc). The last two are checked against the
## real search list, so the offer can never point at a file my-tm would not read.
config_offer_paths() {
	if [ -n "$CONFIG_OFFER_DIR" ] && [ -n "$CONFIG_SEARCH_DIR" ]; then
		printf '%s\n' "$CONFIG_OFFER_DIR/my-tm.conf"
	fi
	_co_all=$(config_search_paths)
	for _co_p in /etc/my-tm.conf "$HOME/.my-tm.conf"; do
		printf '%s\n' "$_co_all" | grep -qxF "$_co_p" && printf '%s\n' "$_co_p"
	done
	return 0
}

## The first config a plain run finds. It iterates config_search_paths -- the
## very list the missing-config offer is filtered through -- so what my-tm
## offers and what it loads cannot drift. A private directory walk here once
## offered the bare name my-tm while only ever loading my-tm.conf.
config_search_first() {
	for _f in $(config_search_paths); do
		if [ -f "$_f" ]; then
			[ -f "$_f.GLOBAL" ] && printf '%s\n' "$_f.GLOBAL"
			printf '%s\n' "$_f"
			return 0
		fi
	done
	return 1
}

config_candidates() {
	if [ -n "${MY_TM_CONFIG:-}" ]; then
		printf '%s\n' "$MY_TM_CONFIG"
		return 0
	fi
	if [ -n "$CONFIG_FILE" ]; then
		printf '%s\n' "$CONFIG_FILE"
		return 0
	fi
	config_search_first
}

load_config() {
	_list=$(config_candidates) || {
		dbg "no config found; running on built-in defaults"
		return 1
	}
	_tmp=$(printf '%s\n' "$_list")
	while IFS= read -r _f; do
		[ -n "$_f" ] || continue
		[ -f "$_f" ] || err "config not found: $_f"
		# shellcheck source=/dev/null
		. "$_f"
		CONFIG_SOURCED="$CONFIG_SOURCED $_f"
		dbg "sourced config: $_f"
	done <<_EOF
$_tmp
_EOF
	return 0
}

## Per-location parameters. Each is an uppercase NAME whose default is
## NAME_DEFAULT; a config sets it for one location in set_location_parameters(),
## which sees that location's handle in $LOCATION. Every loaded config file may
## define the function, and each one is called in load order (the site's, then
## the host's). The shell keeps only the LAST function of a name, so each file is
## sourced again right before its own is called. All of it in a subshell: nothing
## set for one location reaches the next, or my-tm itself.
LOCATION_PARAMETERS="THIN_POLICY_TO_KEEP POST_BACKUP HEALTH_MAX_AGE INDEX_INTERVAL"
## What a BACKUP SET may set for itself.  Same shape as the per-location
## parameters above, and the same mechanism -- see backup_param().
BACKUP_PARAMETERS="BACKUP_ENGINE BACKUP_TARGET BACKUP_SCHEDULE PRE_BACKUP_CMD POST_BACKUP_CMD"
## The engines my-tm can run a set with.  A set may not be named after one:
## set_backup_parameters() is asked for both, so the two share a key space.
BACKUP_ENGINES="timemachine ccc"

loc_param() {
	case " $LOCATION_PARAMETERS " in
		*" $2 "*) : ;;
		*) err "loc_param: '$2' is not a per-location parameter" ;;
	esac
	(
		for _lp_n in $LOCATION_PARAMETERS; do
			eval "$_lp_n=\${${_lp_n}_DEFAULT-}"
		done
		for _lp_f in $CONFIG_SOURCED; do
			unset -f set_location_parameters 2>/dev/null
			# shellcheck source=/dev/null
			. "$_lp_f" >/dev/null 2>&1
			command -v set_location_parameters >/dev/null 2>&1 || continue
			# shellcheck disable=SC2034  # read by the config's set_location_parameters
			LOCATION="$1"
			set_location_parameters
		done
		eval "printf '%s\n' \"\${$2-}\""
	)
}

## Every backup job this config asks for, one label per line -- what the
## install, the uninstall and the job list all walk, so none of them can
## forget a set's job.
backup_jobs_all() {
	for _bja in $(backup_sets_all); do
		[ -n "$(backup_param "$_bja" BACKUP_SCHEDULE)" ] || continue
		backup_job_label "$_bja"
	done
}

## The launchd job that runs one set. The Time Machine set keeps the label
## it has always had, so no machine's installed job is renamed.
backup_job_label() {            # <set>
	case "$1" in
		timemachine) printf '%s\n' "$BACKUP_JOB" ;;
		*)           printf '%s.%s\n' "$BACKUP_JOB" "$1" ;;
	esac
}

## A command the config asked to run around a backup. It is a command LINE,
## not something my-tm interprets, so the shell runs it as written. A hook
## that fails is reported and the backup goes on: the backup is the job, the
## hook is around it.
backup_run_cmd() {              # <when> <command line>
	[ -n "${2:-}" ] || return 0
	msg "$1: $2"
	sh -c "$2" || warn "the $1 command exited $? -- the backup goes on [$2]"
	return 0
}

## Every backup set there is. `timemachine` is always one -- it is what my-tm
## has always done -- so a config that names no set still has exactly one.
backup_sets_all() {
	printf 'timemachine\n'
	for _bsa_n in $BACKUP_SETS; do
		## checked HERE, the one place BACKUP_SETS is read: a set named after
		## an engine would make the config's set_backup_parameters ambiguous,
		## because it is asked for both.
		case " $BACKUP_ENGINES " in
			*" $_bsa_n "*) err "backup set '$_bsa_n' is named after an engine -- set_backup_parameters is asked for both, so the two would collide; rename the set" ;;
		esac
		printf '%s\n' "$_bsa_n"
	done
}

## One parameter of one set.  The config's set_backup_parameters() is asked
## TWICE -- with the ENGINE name, then with the SET name -- so the set wins
## over the engine and the engine over the _DEFAULT.  The engine has to be
## learnt from the set first, which is the third call below.
backup_param() {                # <set> <NAME>
	case " $BACKUP_PARAMETERS " in
		*" $2 "*) : ;;
		*) err "backup_param: '$2' is not a per-backup parameter" ;;
	esac
	(
		_bp_reset() { for _bp_n in $BACKUP_PARAMETERS; do eval "$_bp_n=\${${_bp_n}_DEFAULT-}"; done; }
		_bp_ask() {
			for _bp_f in $CONFIG_SOURCED; do
				unset -f set_backup_parameters 2>/dev/null
				# shellcheck source=/dev/null
				. "$_bp_f" >/dev/null 2>&1
				command -v set_backup_parameters >/dev/null 2>&1 || continue
				for _bp_a in "$@"; do set_backup_parameters "$_bp_a"; done
			done
		}
		_bp_reset; _bp_ask "$1"          # what engine does this set run?
		_bp_eng="${BACKUP_ENGINE:-}"
		_bp_reset; _bp_ask "$_bp_eng" "$1"
		eval "printf '%s\n' \"\${$2-}\""
	)
}

## The engine of a set, checked: an unknown one would otherwise be discovered
## at 03:00, by a job with nobody watching.
backup_engine_of() {            # <set>
	_beo=$(backup_param "$1" BACKUP_ENGINE)
	case " $BACKUP_ENGINES " in
		*" ${_beo:-} "*) printf '%s\n' "$_beo"; return 0 ;;
	esac
	err "backup set '$1' asks for engine '${_beo:-}' -- my-tm runs: $BACKUP_ENGINES"
}

## The set my-tm was asked to run, checked: a name nobody configured would
## otherwise be discovered at 03:00, by a job with nobody watching.
backup_set_resolve() {          # [<set>] -> <set>
	_bsr="${1:-timemachine}"
	_bsr_all=$(backup_sets_all) || return 1
	printf '%s\n' "$_bsr_all" | grep -qx "$_bsr" ||
		err "no backup set '$_bsr' -- there is: $(printf '%s' "$_bsr_all" | tr '\n' ' ')"
	printf '%s\n' "$_bsr"
}

## Settings that were renamed or removed. A config still setting one is
## stopped, naming what replaced it: ignoring it silently would change what the
## backups keep, and when a disk is ejected.
##
## A key arrives here once every machine's config has been migrated. Before
## that it is read under its new name with a warning instead, so one release
## does not fail every machine ahead of the rollout step that renames it.
config_refuse_old_names() {
	for _on in \
		THIN_POLICY_TO_KEEP:THIN_POLICY_TO_KEEP_DEFAULT \
		THIN_POLICY_PER_LOCATION:set_location_parameters \
		POST_BACKUP:POST_BACKUP_DEFAULT \
		POST_BACKUP_PER_LOCATION:set_location_parameters \
		HEALTH_MAX_AGE_H:HEALTH_MAX_AGE_DEFAULT \
		AUTODETECT_LOCAL_TM_BACKUPS:REMOVED \
		JOBS_ACCESS_NETWORK_VOLUMES:REMOVED \
		INDEX_REMOTE_COPY:SHADOW_SSH_INDEX_FILES \
		BACKUP_SCHEDULE:BACKUP_SCHEDULE_DEFAULT \
		LOCAL_SNAP_INTERVAL:FS_SNAP_INTERVAL \
		LOCAL_SNAP_KEEP_H:FS_SNAP_KEEP_H \
		LOCAL_SNAP_MAX:FS_SNAP_MAX; do
		_on_old=${_on%%:*}
		eval "_on_set=\${$_on_old+set}"
		[ -n "$_on_set" ] || continue
		## removed outright: there is nothing to use instead, so say why
		case "$_on_old:${_on#*:}" in
			AUTODETECT_LOCAL_TM_BACKUPS:REMOVED)
				err "$_on_old is no longer read (config:$CONFIG_SOURCED) -- detection is always on now; remove the line" ;;
			JOBS_ACCESS_NETWORK_VOLUMES:REMOVED)
				err "$_on_old is no longer read (config:$CONFIG_SOURCED) -- a sparsebundle on a share is read over ssh on the host that stores it; remove the line" ;;
			*:REMOVED) err "$_on_old is no longer read (config:$CONFIG_SOURCED) -- remove the line" ;;
			*) err "$_on_old is no longer read (config:$CONFIG_SOURCED) -- use ${_on#*:} instead; $US --create-config shows the current names" ;;
		esac
	done
	return 0
}

cmd_create_config() {
	_dest="${1:-}"
	if [ -z "$_dest" ]; then
		_default_config_content
		return 0
	fi
	[ -e "$_dest" ] && err "refusing to overwrite: $_dest"
	_default_config_content >"$_dest" || err "cannot write: $_dest"
	msg "wrote default config: $_dest"
	return 0
}

#############################################################################
## PRIMITIVES
#############################################################################

is_root() { [ "$(id -u)" -eq 0 ]; }

## Full Disk Access, which tmutil delete/verifychecksums/listbackups all need.
##
## TCC denies the READ, not the stat, so [ -r ] answers yes and the open then
## fails -- the probe has to actually read a byte. The path is a variable so the
## tests can point it at something unreadable and check the negative case.
FDA_PROBE="/Library/Application Support/com.apple.TCC/TCC.db"

has_full_disk_access() {
	[ -e "$FDA_PROBE" ] || return 0     # nothing to prove it against; assume fine
	head -c 1 "$FDA_PROBE" >/dev/null 2>&1
}

require_root() {
	is_root && return 0
	err "$1 needs root: re-run with sudo."
}

## the user who invoked us, even under sudo -- their home is where per-user
## files (completion, overlay cache) belong, never root's.
invoking_user() { printf '%s\n' "${SUDO_USER:-$(id -un)}"; }

invoking_home() {
	_u=$(invoking_user)
	if [ "$_u" = "$(id -un)" ]; then
		printf '%s\n' "$HOME"
	else
		printf '%s\n' "$(dscl . -read "/Users/$_u" NFSHomeDirectory 2>/dev/null |
			sed -n 's/^NFSHomeDirectory: //p')"
	fi
}

need_dir() {
	[ -d "$1" ] && return 0
	mkdir -p "$1" 2>/dev/null || return 1
	return 0
}

## atomic_write <file>   -- stdin becomes <file>, all-or-nothing.
## The mode of a file my-tm writes is decided by its DIRECTORY: where the group
## may read the directory, the group may read the file (0640); anywhere else it
## stays private (0600). Its group already comes from the directory, which is
## where BSD puts a new file.
file_mode_from_dir() {
	case "$(stat -f '%Sp' "$(dirname "$1")" 2>/dev/null)" in
		????r*) chmod 0640 "$1" 2>/dev/null ;;
		*)      chmod 0600 "$1" 2>/dev/null ;;
	esac
	return 0
}

atomic_write() {
	_f="$1"
	_d=$(dirname "$_f")
	need_dir "$_d" || return 1
	_t=$(mktemp "$_d/.my-tm.XXXXXX") || return 1
	cat >"$_t" || { rm -f "$_t"; return 1; }
	## mktemp makes every temp 0600 and mv carries that onto the target -- which
	## left the shared cache unreadable to the group it is shared with
	file_mode_from_dir "$_t"
	mv -f "$_t" "$_f" || { rm -f "$_t"; return 1; }
	return 0
}

## true when any component of <path> is writable by group or other -- the test
## --install uses to refuse installing a job that runs a binary someone else
## could rewrite.
## WHICH directory in the chain anyone but root can write -- the one to fix.
## Naming the path that was asked about is no help: it is almost never the one
## with the loose mode, and a message that repeats the question as its own
## answer sends the reader in a circle.
path_user_writable_at() {
	_pw="$1"
	while :; do
		_pws=$(stat -f '%Sp' "$_pw" 2>/dev/null) || return 1
		case "$_pws" in
			?????w???? | ????????w?) printf '%s is %s\n' "$_pw" "$_pws"; return 0 ;;
		esac
		case "$_pw" in /|"") return 1 ;; esac
		_pw=$(dirname "$_pw")
	done
}

path_is_user_writable() {
	_p="$1"
	[ -e "$_p" ] || return 1
	while :; do
		## symbolic form (drwxr-xr-x): char 6 is group-write, char 9 other-write.
		## Octal would have to be de-zero-padded before $(( )) reads it as decimal.
		_s=$(stat -f '%Sp' "$_p" 2>/dev/null) || return 1
		case "$_s" in
			?????w????) return 0 ;;
		esac
		case "$_s" in
			????????w?) return 0 ;;
		esac
		[ "$_p" = "/" ] && return 1
		_p=$(dirname "$_p")
	done
}

#############################################################################
## SIZES, TIMES
#############################################################################

human_bytes() {
	awk -v b="${1:-0}" 'BEGIN{
		if (b == "" || b == "-") { print "-"; exit }
		split("B K M G T P", u, " ");
		i = 1;
		while (b >= 1024 && i < 6) { b /= 1024; i++ }
		if (i == 1)      printf "%dB\n", b;
		else if (b < 10) printf "%.2f%s\n", b, u[i];
		else             printf "%.1f%s\n", b, u[i];
	}'
}

## Counting lines.  NEVER `grep -c ... || echo 0`: grep -c PRINTS the count and
## ALSO exits 1 when there are no matches, so the fallback fires on success and
## the caller reads "0\n0".
count_lines() { awk 'length > 0 { n++ } END { print n + 0 }'; }
count_match() { awk -v p="$1" 'index($0, p) > 0 { n++ } END { print n + 0 }'; }

## a size column that is honest about not knowing yet
size_or_q() {
	if [ "${1:--}" = "-" ]; then printf '?'; else human_bytes "$1"; fi
}

human_count() {
	awk -v n="${1:-0}" 'BEGIN{
		if (n == "" || n == "-") { print "-"; exit }
		if (n < 1000)      { printf "%d\n", n; exit }
		if (n < 1000000)   { printf "%.1fk\n", n/1000; exit }
		printf "%.1fM\n", n/1000000;
	}'
}

## seconds -> 14m / 2d / 329d
human_age() {
	awk -v s="${1:-0}" 'BEGIN{
		if (s < 0) s = 0;
		if (s < 3600)  { printf "%dm\n", int(s/60);   exit }
		if (s < 86400) { printf "%dh\n", int(s/3600); exit }
		printf "%dd\n", int(s/86400);
	}'
}

now_epoch() { date '+%s'; }

## snapshot name (2026-08-20-155805) -> epoch, in local time as macOS names them
ts_to_epoch() {
	date -j -f '%Y-%m-%d-%H%M%S' "$1" '+%s' 2>/dev/null
}

## snapshot name -> display form 2026-08-20_1558.05
ts_display() {
	_t="$1"
	_d="${_t%-*}"
	_hms="${_t##*-}"
	case "$_hms" in
		??????) printf '%s_%s.%s\n' "$_d" "${_hms%??}" "${_hms#????}" ;;
		*)      printf '%s\n' "$_t" ;;
	esac
}

## epoch -> snapshot-name form
epoch_to_ts() { date -j -f '%s' "$1" '+%Y-%m-%d-%H%M%S' 2>/dev/null; }

## plist date "2026-03-15 23:19:11 +0000" -> epoch
plist_date_to_epoch() {
	_s="${1% +0000}"
	date -j -u -f '%Y-%m-%d %H:%M:%S' "$_s" '+%s' 2>/dev/null
}

## <TTL> -> seconds.  7m / 4h / 2d / 5h3m.  A bare number, a zero total and
## anything else are refused -- the unit is the point of asking.
parse_ttl() {
	awk -v s="$1" 'BEGIN{
		total = 0; rest = s;
		if (rest !~ /^([0-9]+[mhd])+$/) { exit 1 }
		while (match(rest, /^[0-9]+[mhd]/)) {
			chunk = substr(rest, 1, RLENGTH);
			rest  = substr(rest, RLENGTH + 1);
			unit  = substr(chunk, length(chunk), 1);
			n     = substr(chunk, 1, length(chunk) - 1) + 0;
			if (unit == "m") total += n * 60;
			else if (unit == "h") total += n * 3600;
			else total += n * 86400;
		}
		if (total <= 0) { exit 1 }
		print total;
	}'
}

## <N>s|m|h|d -> seconds (schedules and intervals; bare number = seconds)
parse_interval() {
	awk -v s="$1" 'BEGIN{
		if (s ~ /^[0-9]+$/)      { print s + 0; exit }
		if (s !~ /^[0-9]+[smhd]$/) { exit 1 }
		u = substr(s, length(s), 1); n = substr(s, 1, length(s)-1) + 0;
		if (u == "s") print n;
		else if (u == "m") print n * 60;
		else if (u == "h") print n * 3600;
		else print n * 86400;
	}'
}

#############################################################################
## SNAPSHOT IDs  (deterministic; the cache is an index, never the authority)
#############################################################################

md5_file() {
	if command -v md5 >/dev/null 2>&1; then
		md5 -q "$1" 2>/dev/null
	else
		openssl md5 <"$1" 2>/dev/null | sed 's/.*= *//'
	fi
}

md5_hex() {
	if command -v md5 >/dev/null 2>&1; then
		md5 -q -s "$1"
	else
		printf '%s' "$1" | openssl md5 2>/dev/null | sed 's/.*= *//'
	fi
}

## Crockford base32 (no i l o u), lowercase, from the first 40 bits of a hex
## digest -- 8 characters, of which we normally use the first ID_LEN.
crock32() {
	awk -v h="$1" 'BEGIN{
		alpha = "0123456789abcdefghjkmnpqrstvwxyz";
		hx    = "0123456789abcdef";
		n = 0;
		for (i = 1; i <= 10; i++) {
			v = index(hx, tolower(substr(h, i, 1))) - 1;
			if (v < 0) v = 0;
			n = n * 16 + v;
		}
		out = "";
		for (i = 8; i >= 1; i--) {
			p = 1; for (k = 1; k < i; k++) p = p * 32;
			d = int(n / p); n = n - d * p;
			out = out substr(alpha, d + 1, 1);
		}
		print out;
	}'
}

## snap_id <destination-uuid> <timestamp> [<len>]
snap_id() {
	_len="${3:-$ID_LEN}"
	_full=$(crock32 "$(md5_hex "$1|$2")")
	printf '%s\n' "$(echo "$_full" | cut -c "1-$_len")"
}

## true when a word could be mistaken for an ID: 6..8 chars, all from the ID
## alphabet.  `backup` passes (it has a u, which Crockford excludes).
is_id_word() {
	case "$1" in
		[0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z]|\
		[0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z]|\
		[0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z][0-9a-hjkmnp-tv-z])
			return 0 ;;
	esac
	return 1
}

## a handle proposal -> slug (lowercase, alnum and dashes)
slug() {
	printf '%s\n' "$1" | tr '[:upper:]' '[:lower:]' |
		sed -e 's/[^a-z0-9]\{1,\}/-/g' -e 's/^-//' -e 's/-$//'
}

#############################################################################
## CACHE LOCATIONS
##   shared dir is root-written, group-readable; every other user writes to
##   their own overlay.  Readers merge: shared first, overlay on top.
#############################################################################

cache_write_dir() {
	if [ -d "$CACHE_DIR" ] && [ -w "$CACHE_DIR" ]; then
		printf '%s\n' "$CACHE_DIR"
	elif is_root; then
		need_dir "$CACHE_DIR" && printf '%s\n' "$CACHE_DIR" || printf '%s\n' "$CACHE_DIR_USER"
	else
		need_dir "$CACHE_DIR_USER" >/dev/null 2>&1
		printf '%s\n' "$CACHE_DIR_USER"
	fi
}

## Where mounts really go.  $MOUNT_ROOT is the shared location --install
## creates; an ordinary user who has never run --install cannot create it,
## and must still be able to mount a snapshot, so fall back to their own
## overlay.  Resolved once at startup, so every later use agrees.
mount_root_resolve() {
	if [ -d "$MOUNT_ROOT" ] && [ -w "$MOUNT_ROOT" ]; then
		printf '%s\n' "$MOUNT_ROOT"
	elif [ ! -e "$MOUNT_ROOT" ] && mkdir -p "$MOUNT_ROOT" 2>/dev/null; then
		printf '%s\n' "$MOUNT_ROOT"
	else
		printf '%s/mount\n' "$CACHE_DIR_USER"
	fi
	return 0
}

## every dir a reader must consult, shared first
cache_read_dirs() {
	[ -d "$CACHE_DIR" ] && printf '%s\n' "$CACHE_DIR"
	[ -d "$CACHE_DIR_USER" ] && [ "$CACHE_DIR_USER" != "$CACHE_DIR" ] &&
		printf '%s\n' "$CACHE_DIR_USER"
	return 0
}

#############################################################################
## LOCATIONS
##   locations.tsv:  HANDLE <TAB> TARGET <TAB> [REMOTE-INSTALL-DIR]
##   TARGET is a local path, an ssh target host:/path, or the word `local`.
#############################################################################

## ONE list, in the shared cache dir, whoever runs my-tm: a location belongs to
## the MACHINE, not to a person. A per-user copy would be listed for that user
## alone and never refreshed, checked or indexed by the daemons, which run as
## root and read this file.
locations_file() { printf '%s/locations.tsv\n' "$CACHE_DIR"; }

## write the location list from stdin (the tests restore it this way)
cache_write_locations() {
	_cwl=$(locations_file)
	grep -v '^[[:space:]]*$' | atomic_write "$_cwl" 2>/dev/null || true
	locations_run_cache_drop
	return 0
}

## The shared list is root's to write. Refuse in one line that names the very
## command to run again, rather than writing a private copy nobody's daemon
## reads.
locations_writable() {
	_lw_f=$(locations_file)
	if [ -f "$_lw_f" ]; then
		[ -w "$_lw_f" ] && return 0
	else
		need_dir "$(dirname "$_lw_f")" >/dev/null 2>&1
		[ -w "$(dirname "$_lw_f")" ] && return 0
	fi
	err "$_lw_f is the shared location list: needs root -- rerun as root: $US ${1:-}"
}

## a per-user list from before that rule: no longer read, named once so the
## locations in it do not just vanish
locations_user_file() {
	[ -n "${CACHE_DIR_USER:-}" ] || return 1
	[ "$CACHE_DIR_USER" != "$CACHE_DIR" ] || return 1
	[ -f "$CACHE_DIR_USER/locations.tsv" ] || return 1
	printf '%s/locations.tsv\n' "$CACHE_DIR_USER"
}

locations_user_file_note() {
	_luf=$(locations_user_file) || return 0
	_lun=$(grep -cv '^[[:space:]]*\(#.*\)\{0,1\}$' "$_luf" 2>/dev/null) || _lun=0
	[ "$_lun" -gt 0 ] || return 0
	note "$_lun location(s) in $_luf are no longer read -- locations are shared now, add them again as root:"
	awk -F'\t' 'NF && $1 !~ /^[[:space:]]*#/ { printf "  %s add %s %s\n", us, $2, $1 }' us="$US" "$_luf" |
		while IFS= read -r _lul; do minor "${_lul# }"; done
	return 0
}

## every registered location, shared file first, then this user's own
locations_registered() {
	_lr=$(locations_file)
	[ -f "$_lr" ] || return 0
	grep -v '^[[:space:]]*#' "$_lr" 2>/dev/null | grep -v '^[[:space:]]*$'
	return 0
}

## tmutil's own destinations -> handle <TAB> mountpoint <TAB> "" <TAB> uuid
destinations_scan() {
	## A destination with NO "Mount Point:" line is ejected or otherwise not
	## attached. tmutil still knows it, and it MUST still be listed: dropping it
	## would hide exactly the case status exists for -- a disk that has not
	## been backed up to for days. Its conventional path stands in as the label
	## while it is away; nothing reads that path until it is really mounted.
	## A Network destination never has that line: its store is the volume of
	## the bundle Time Machine attached from the share, when it has.
	_ds=$(tmutil destinationinfo 2>/dev/null | awk '
		/^Name +:/        { sub(/^[^:]*: */, ""); name = $0 }
		/^Kind +:/        { sub(/^[^:]*: */, ""); kind = $0 }
		/^URL +:/         { sub(/^[^:]*: */, ""); url  = $0 }
		/^Mount Point +:/ { sub(/^[^:]*: */, ""); mp   = $0 }
		/^ID +:/          { sub(/^[^:]*: */, ""); id   = $0;
		                    if (name != "") {
		                        if (mp == "") mp = "-";
		                        if (url == "") url = "-";
		                        if (kind == "") kind = "-";
		                        if (id == "") id = "-";
		                        printf "%s\t%s\t%s\t%s\t%s\n", name, mp, id, kind, url;
		                    }
		                    name = ""; kind = ""; mp = ""; id = ""; url = "" }
	')
	[ -n "$_ds" ] || return 0
	## "-" for an empty field: a tab is IFS white space, so read would let an
	## empty field vanish and shift the rest
	while IFS="$(printf '\t')" read -r _ds_n _ds_m _ds_i _ds_k _ds_u; do
		if [ "$_ds_m" = "-" ]; then
			_ds_m=""
			[ "$_ds_k" = "Network" ] && [ "$_ds_u" != "-" ] &&
				_ds_m=$(network_store_mountpoint "$_ds_u")
			[ -n "$_ds_m" ] || _ds_m="/Volumes/$_ds_n"
		fi
		[ "$_ds_i" = "-" ] && _ds_i=""
		[ "$_ds_k" = "-" ] && _ds_k=""
		printf '%s\t%s\t%s\t%s\n' "$_ds_n" "$_ds_m" "$_ds_i" "$_ds_k"
	done <<_EOF
$_ds
_EOF
	return 0
}

## all locations: registered + (optionally) autodetected + the `local` pseudo
## emits: handle <TAB> target <TAB> installdir
##
## Built ONCE per run. A single status used to rebuild it 35 times -- every
## handle lookup starts here -- at ~20 ms each (tmutil, the image-scan cache's
## age check, a pass of awk per row): 0.7 s of a 1.8 s run. Kept in a FILE in the
## run directory, since nearly every caller reaches it through $(...), where a
## variable would die with the subshell. Every write to locations.tsv drops it.
locations_all() {
	if [ "$RUN_CACHE" = "1" ]; then
		[ -f "$RUN_DIR/locations" ] && { cat "$RUN_DIR/locations"; return 0; }
		if locations_all_build >"$RUN_DIR/locations.new" 2>/dev/null &&
		   mv -f "$RUN_DIR/locations.new" "$RUN_DIR/locations"; then
			cat "$RUN_DIR/locations"
			return 0
		fi
	fi
	locations_all_build
}

## the run's location list is stale the moment locations.tsv changes
locations_run_cache_drop() {
	rm -f "$RUN_DIR/locations" 2>/dev/null
	return 0
}

locations_all_build() {
	_seen=""
	_seenpaths=""
	_reg=$(locations_registered)
	if [ -n "$_reg" ]; then
		while IFS= read -r _l; do
			[ -n "$_l" ] || continue
			_h=$(printf '%s' "$_l" | awk -F'\t' '{print $1}')
			[ -n "$_h" ] || continue
			_seen="$_seen $_h"
			_seenpaths="$_seenpaths $(printf '%s' "$_l" | awk -F'\t' '{print $2}')"
			printf '%s\n' "$_l"
		done <<_EOF
$_reg
_EOF
	fi
	## Time Machine's own destinations, always: what this Mac is set up to back
	## up to is not a matter of taste. A disk already registered is skipped by
	## its TARGET, not just by its handle -- otherwise the same disk appears
	## twice, once under the name you gave it and once under its volume name.
	_dst=$(destinations_scan)
	if [ -n "$_dst" ]; then
		while IFS="$(printf '\t')" read -r _name _mp _id _kind; do
			[ -n "${_mp:-}" ] || continue
			case " $_seenpaths " in *" $_mp "*) continue ;; esac
			_h=$(slug "$_name")
			case " $_seen " in *" $_h "*) continue ;; esac
			## a handle that could read as an ID is unusable (rung 1 wins)
			is_id_word "$_h" && _h="${_h}-tm"
			_seen="$_seen $_h"
			_seenpaths="$_seenpaths $_mp"
			printf '%s\t%s\t\n' "$_h" "$_mp"
		done <<_EOF
$_dst
_EOF
	fi
	## this Mac's own backups inside a sparsebundle on a mounted volume -- a
	## destination it may have stopped using, whose history is still there
	_imgs=$(autodetect_images)
	if [ -n "$_imgs" ]; then
		while IFS= read -r _b; do
			[ -n "$_b" ] || continue
			case " $_seenpaths " in *" $_b "*) continue ;; esac
			_h=$(slug "$(basename "$_b" .sparsebundle)")
			is_id_word "$_h" && _h="${_h}-tm"
			case " $_seen " in *" $_h "*) _h="${_h}-img" ;; esac
			case " $_seen " in *" $_h "*) continue ;; esac
			_seen="$_seen $_h"
			_seenpaths="$_seenpaths $_b"
			printf '%s\t%s\t\n' "$_h" "$_b"
		done <<_EOF
$_imgs
_EOF
	fi
	## stores named by path this run (loc_resolve ... adhoc), never persisted
	[ -f "$(loc_adhoc_file)" ] && cat "$(loc_adhoc_file)"
	case " $_seen " in
		*" local "*) : ;;
		*) printf 'local\tlocal\t\n' ;;
	esac
	return 0
}

## A handle ends up in half a dozen file names -- $MOUNT_ROOT/<handle>,
## usage.<handle>.tsv, .manifest.<handle>, <handle>.db, <handle>.covered -- and
## in a TAB-separated row. So: letters, digits, - . @ only, and never leading
## with - or . (an option, or a dotfile). `horse@ada' is exactly why @ is in.
handle_is_sane() {
	case "${1:-}" in
		"" | -* | .*) return 1 ;;
		*[!A-Za-z0-9.@-]*) return 1 ;;
	esac
	return 0
}

## A location, by HANDLE or by TARGET. The path matters for ssh: handles are
## this machine's names for things and the remote has its own, so machine to
## machine my-tm names a location by the one thing both ends agree on -- where
## the store actually is. A handle always wins, so a path can never shadow one.
##
## awk must CONSUME the whole pipe here: an early `exit` closes it and the
## producing printf takes a SIGPIPE, which surfaces as a write error.
loc_line() {
	_want="$1"
	locations_all | awk -F'\t' -v w="$_want" '
		$1 == w && !h { print; h = 1 }
		$2 == w && p == "" { p = $0 }
		END { if (h) exit 0
		      if (p != "") { print p; exit 0 }
		      exit 1 }'
}

## A location someone NAMED, as its handle: by handle, by target path, or --
## with "adhoc", for commands that only read -- a Time Machine store the path
## points at that nothing has registered or detected. That last case is exactly
## what a remote is sent: machine to machine a location is named by its path,
## and the far side need not have registered it (ada answered "no such
## location" for horse's old bundle, so horse@ada showed nothing at all). Such a
## store joins THIS run's location list under a handle of its own and is never
## written to locations.tsv. A path is accepted only if it holds a store:
## backup_manifest.plist at its root, or a disk image with its Info.plist.
## Resolving to the handle matters on its own too: a path used AS a handle ends
## up in cache keys and mount directory names, and a path contains "/".
loc_resolve() {                 # <name> [adhoc]
	_lv=$(loc_line "$1" 2>/dev/null | awk -F'\t' '{print $1}')
	if [ -n "$_lv" ]; then
		## a store only ever named by path is in the run's list after the first
		## read -- but it is still not a LOCATION to anything that writes the
		## list, or it would be saved into locations.tsv by the back door
		if [ "${2:-}" != "adhoc" ] && loc_is_adhoc "$_lv"; then
			return 1
		fi
		printf '%s\n' "$_lv"
		return 0
	fi
	[ "${2:-}" = "adhoc" ] || return 1
	case "$1" in /*) : ;; *) return 1 ;; esac
	if is_image_target "$1"; then
		[ -f "$1/Info.plist" ] || [ -f "$1" ] || return 1
	else
		[ -f "$1/backup_manifest.plist" ] || return 1
	fi
	_lv_b=$(basename "$1"); _lv_b=${_lv_b%.sparsebundle}
	_lv_h="path-$(slug "$_lv_b")"; _lv_n="$_lv_h"; _lv_i=1
	while loc_line "$_lv_n" >/dev/null 2>&1; do
		_lv_i=$(( _lv_i + 1 )); _lv_n="$_lv_h-$_lv_i"
	done
	printf '%s\t%s\t\n' "$_lv_n" "$1" >>"$(loc_adhoc_file)"
	locations_run_cache_drop
	printf '%s\n' "$_lv_n"
}

## This run's list of stores named by PATH: handle <TAB> target. Never
## persisted -- it lives and dies with the run directory.
loc_adhoc_file() { printf '%s/adhoc\n' "$RUN_DIR"; }

## was this handle only named by path during this run?
loc_is_adhoc() {
	_la_f=$(loc_adhoc_file)
	[ -f "$_la_f" ] || return 1
	awk -F'\t' -v h="$1" '$1 == h {f = 1} END {exit(f ? 0 : 1)}' "$_la_f"
}

## A store named by a PATH is READ, never OPENED. Attaching a sparsebundle is
## minutes, and the caller is usually another Mac waiting on one line of its
## status: that is how a status on horse made ada attach a 4 TB bundle for a
## day. --cached was the half of that the caller asks for; this is the half it
## should not have to ask for. A path is also nobody's registered destination
## -- a handle has an owner who chose to carry the cost of opening it, a path
## someone typed has not.
## Opening one is what refresh, index, mount and verify are for: they
## name the store they open, and refresh is what fills this cache.
## A store that is ALREADY attached is read live like any other -- the rule is
## about opening one, not about the path -- and a path that is a plain
## directory costs nothing to read, so neither is refused here.
loc_read_without_opening() {    # <handle>
	loc_is_adhoc "$1" || return 1
	[ "$(loc_kind "$1")" = "image" ] || return 1
	! image_mountpoint "$(loc_target "$1")" >/dev/null 2>&1
}

## one field of a location's row, in ONE awk: loc_line piped into a second awk
## to pick a field forked twice for every handle lookup, dozens of times a run
loc_field() {                   # <name> <field>
	locations_all | awk -F'\t' -v w="$1" -v n="$2" '
		$1 == w && !h { r = $n; h = 1 }
		$2 == w && p == "" { p = $n; pp = 1 }
		END { if (h) { print r; exit 0 }
		      if (pp) { print p; exit 0 }
		      exit 1 }'
}

loc_target() { loc_field "$1" 2; }
loc_install_dir() { loc_field "$1" 3; }

## The INDEX column of locations.tsv: 1 opted in, 0 opted out, empty means the
## setting decides. A location that has only been DETECTED has no row at all,
## so it reads empty until something is written for it.
loc_index_pref() { loc_field "$1" 4; }

## Is this location indexed without being named? An explicit choice wins;
## otherwise AUTO_INDEX_TM_BACKUP_DISKS covers the Time Machine stores on a disk
## attached to this Mac. Never `local` -- indexing the boot volume's own
## snapshots is a decision, not a default -- and never an ssh location, which
## its own host's config decides for. Call it in a subshell: loc_target sets the
## same scratch variables its callers use.
loc_indexes() {
	case "$(loc_index_pref "$1")" in
		1) return 0 ;;
		0) return 1 ;;
	esac
	[ "${AUTO_INDEX_TM_BACKUP_DISKS:-0}" = "1" ] || return 1
	case "$(loc_kind "$1")" in disk | image) return 0 ;; esac
	return 1
}

## Write ONE field of a location's row. A detected location has no row yet, so
## this CREATES one -- which is also what makes forget work for it afterwards.
## The caller has already checked that the list is writable.
## Field 3 is where my-tm lives on an ssh host, field 4 the INDEX column.
loc_set_field() {               # <handle> <3|4> <value>
	_sx_h="$1"; _sx_n="$2"; _sx_v="$3"
	## never persist a store that was only named by path this run
	loc_is_adhoc "$_sx_h" && return 1
	_sx_l=$(loc_line "$_sx_h") || return 1
	_sx_t=$(printf '%s' "$_sx_l" | awk -F'\t' '{print $2}')
	_sx_i=$(printf '%s' "$_sx_l" | awk -F'\t' '{print $3}')
	_sx_x=$(printf '%s' "$_sx_l" | awk -F'\t' '{print $4}')
	case "$_sx_n" in
		3) _sx_i="$_sx_v" ;;
		4) _sx_x="$_sx_v" ;;
		*) return 1 ;;
	esac
	_sx_f=$(locations_file)
	[ -f "$_sx_f" ] || : >"$_sx_f" 2>/dev/null || return 1
	## rewritten in place, so the row keeps its position in the file
	awk -F'\t' -v h="$_sx_h" -v t="$_sx_t" -v i="$_sx_i" -v v="$_sx_x" '
		$1 == h { printf "%s\t%s\t%s\t%s\n", h, t, i, v; seen = 1; next }
		{ print }
		END { if (!seen) printf "%s\t%s\t%s\t%s\n", h, t, i, v }
	' "$_sx_f" | cache_write_locations
	return 0
}

loc_set_index() { loc_set_field "$1" 4 "$2"; }

## A sparsebundle is a Time Machine store inside a disk image: the store is
## only readable once the image is attached, but its identity is readable
## from Info.plist without attaching anything.
is_image_target() {
	case "$1" in
		*.sparsebundle|*.sparseimage|*.dmg) return 0 ;;
	esac
	return 1
}

## This Mac's own hardware UUID -- the same value a sparsebundle records in its
## MachineID.plist. Overridable so the tests can pretend to be another Mac.
MAC_UUID="${MAC_UUID:-}"

mac_uuid() {
	if [ -n "$MAC_UUID" ]; then printf '%s\n' "$MAC_UUID"; return 0; fi
	ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null |
		sed -nE 's/.*"IOPlatformUUID" = "([^"]*)".*/\1/p' | head -n 1
}

## which Mac a sparsebundle holds the backups OF
bundle_host_uuid() {
	_mp="$1/com.apple.TimeMachine.MachineID.plist"
	[ -f "$_mp" ] || return 1
	## the dots are part of the KEY, not a key path -- plutil needs them escaped,
	## or it goes looking for com -> apple -> backupd -> HostUUID and finds nothing
	plutil -extract 'com\.apple\.backupd\.HostUUID' raw -o - "$_mp" 2>/dev/null
}

## A bundle recording THIS Mac's UUID is this Mac's own backup history. That is
## a fact, not a guess -- which is why it can be picked up automatically, while
## another Mac's backups are only ever added by hand.
bundle_is_mine() {
	_bu=$(bundle_host_uuid "$1") || return 1
	[ -n "$_bu" ] || return 1
	[ "$_bu" = "$(mac_uuid)" ]
}

## Sparsebundles on mounted volumes that belong to this Mac.
##
## Cached briefly: locations_all is called many times per run, and a fork per
## bundle per call would be paid over and over for an answer that changes when
## someone plugs something in, not between two lines of the same table.
autodetect_images() {
	_f="$(cache_write_dir)/images.autodetect"
	if [ -f "$_f" ]; then
		_age=$(( $(now_epoch) - $(stat -f '%m' "$_f" 2>/dev/null || echo 0) ))
		[ "$_age" -lt "${IMAGE_SCAN_TTL:-300}" ] && { cat "$_f"; return 0; }
	fi
	## through atomic_write like every other cache file: a list built in /tmp
	## and moved in kept /tmp's group and mktemp's 0600
	for _b in "${VOLUMES_DIR:-/Volumes}"/*/*.sparsebundle; do
		[ -d "$_b" ] || continue
		## a bundle on a SHARE belongs to the host that stores it: reading it
		## from here means pulling every block over the network (1060 s for
		## horse.sparsebundle on ada). It is reached through ssh instead.
		path_on_network_volume "$_b" && continue
		bundle_is_mine "$_b" || continue
		printf '%s\n' "$_b"
	done | atomic_write "$_f" 2>/dev/null
	cat "$_f" 2>/dev/null
	return 0
}

## local | ssh | image | disk
loc_kind() {
	_t=$(loc_target "$1")
	case "$_t" in local) printf 'local\n'; return 0 ;; esac
	is_remote_target "$_t" && { printf 'ssh\n'; return 0; }
	is_image_target "$_t" && { printf 'image\n'; return 0; }
	printf 'disk\n'
	return 0
}

is_remote_target() {
	case "$1" in
		local|/*) return 1 ;;
		*:/*)     return 0 ;;
	esac
	return 1
}

loc_is_remote() { is_remote_target "$(loc_target "$1")"; }

## Is the host that stores an ssh location actually there? One connection
## attempt, no password prompt, short timeout. Answering "yes" without asking
## is what made health report "no snapshots found" for a host that was merely
## switched off -- a wrong answer dressed up as a real one.
##
## Asked ONCE per run per host: a status asked twice for the same host, at
## ~150 ms an ssh login. The answer is kept for the run -- a host that comes up
## mid-run is seen by the next one, which for a status is seconds away.
remote_reachable() {
	if [ "$RUN_CACHE" = "1" ]; then
		case "$(awk -F'\t' -v h="$1" '$1 == h {a = $2} END {print a}' "$RUN_DIR/reach" 2>/dev/null)" in
			yes) return 0 ;;
			no)  return 1 ;;
		esac
	fi
	if ssh_batch "$1" true >/dev/null 2>&1; then
		_rr_a=yes
	else
		_rr_a=no
	fi
	[ "$RUN_CACHE" = "1" ] && printf '%s\t%s\n' "$1" "$_rr_a" >>"$RUN_DIR/reach"
	[ "$_rr_a" = "yes" ]
}

remote_host() { printf '%s\n' "${1%%:*}"; }
remote_path() { printf '%s\n' "${1#*:}"; }

## The directory holding the store: the target itself for a plain disk, and
## for an image the volume inside it, attaching it on demand. Called only
## when the store must really be READ, so a fresh cache costs no attach.
loc_store_path() {
	_h="$1"
	_t=$(loc_target "$_h")
	case "$(loc_kind "$_h")" in
		local) printf '/System/Volumes/Data\n' ;;
		image)
			if _mp=$(image_attach "$_t"); then
				printf '%s\n' "$_mp"
			else
				## warning here, error where a command named this store: this is
				## reached both from a sweep over every location and from a direct
				## request, and only the caller knows which
				warn "$_h: could not open $_t read-only -- it is not readable right now"
				return 1
			fi
			;;
		*) printf '%s\n' "$_t" ;;
	esac
	return 0
}

## the volume whose APFS snapshots this location holds
loc_volume() { loc_store_path "$1"; }

## device node of a mounted volume (disk5s2)
## The device a volume is mounted from (disk5s2). The mount table already says
## it, in about 10 ms and without asking anything: diskutil info goes through
## diskarbitrationd, which usually answers in 0.1 s but blocked for 11 s while
## an index walk was reading the same disk -- and that call alone made a
## status take 12 s. diskutil stays as the fallback for anything the table
## does not name. Only a real device line counts: a mounted SNAPSHOT of the same
## disk reads "com.apple.TimeMachine....@/dev/disk5s2 on ...".
vol_device() {
	_vd=$(mount_table | awk -v p="$1" '
		$1 ~ /^\/dev\// && index($0, " on " p " (") && !f {
			d = $1; sub(/^\/dev\//, "", d); print d; f = 1
		}')
	if [ -n "$_vd" ]; then
		printf '%s\n' "$_vd"
		return 0
	fi
	_plist=$(tmp_file disk) || return 1
	if diskutil info -plist "$1" >"$_plist" 2>/dev/null; then
		plutil -extract DeviceIdentifier raw -o - "$_plist" 2>/dev/null
	fi
	rm -f "$_plist"
	return 0
}

## The volume a path lives on. diskutil says nothing useful about a plain file,
## so df names the mountpoint and the mountpoint carries the UUID -- the same
## UUID the backup manifest keys its volumeStoreInfo by.
path_volume_mount() { df -P "$1" 2>/dev/null | awk 'NR == 2 {print $6}'; }

path_volume_uuid() {
	_m=$(path_volume_mount "$1")
	[ -n "$_m" ] || return 1
	vol_uuid "$_m"
}

## the source volumes a store holds backups OF, straight from its manifest
loc_source_uuids() {
	_sp=$(loc_store_path "$1" 2>/dev/null) || return 1
	[ -f "$_sp/backup_manifest.plist" ] || return 1
	plutil -p "$_sp/backup_manifest.plist" 2>/dev/null | awk '
		/"volumeStoreInfo" =>/ { inv = 1; next }
		inv && /^      "[0-9A-Fa-f-]+" => \{/ {
			u = $1; gsub(/"/, "", u); print u; inv = 0
		}
	' | sort -u
}

vol_uuid() {
	_plist=$(tmp_file disk) || return 1
	if diskutil info -plist "$1" >"$_plist" 2>/dev/null; then
		plutil -extract VolumeUUID raw -o - "$_plist" 2>/dev/null
	fi
	rm -f "$_plist"
	return 0
}

## the UUID snapshot IDs are derived from: the destination ID when tmutil knows
## this store, else the store volume's own UUID.  Both are stable facts of the
## disk, so an ID survives a cache wipe and matches on another machine.
loc_uuid() {
	_h="$1"
	_t=$(loc_target "$_h")
	case "$_t" in
		local) vol_uuid /System/Volumes/Data; return 0 ;;
	esac
	is_remote_target "$_t" && { printf '%s\n' "$_t"; return 0; }
	## a sparsebundle carries its own uuid in Info.plist, readable WITHOUT
	## attaching it -- so snapshot IDs are stable even for a store that is
	## offline, and survive the share being mounted somewhere else
	if is_image_target "$_t" && [ -f "$_t/Info.plist" ]; then
		_iu=$(plutil -extract uuid raw -o - "$_t/Info.plist" 2>/dev/null)
		[ -n "$_iu" ] && { printf '%s\n' "$_iu"; return 0; }
	fi
	_d=$(destinations_scan | awk -F'\t' -v mp="$_t" '$2 == mp && !f { print $3; f = 1 }')
	if [ -n "$_d" ]; then
		printf '%s\n' "$_d"
	else
		vol_uuid "$_t"
	fi
	return 0
}

loc_reachable() {
	_t=$(loc_target "$1")
	case "$_t" in
		local) return 0 ;;
	esac
	is_remote_target "$_t" && { remote_reachable "$(remote_host "$_t")"; return $?; }
	## an image only has to BE there; opening it is a separate, later cost
	is_image_target "$_t" && { [ -f "$_t/Info.plist" ] || [ -f "$_t" ]; return $?; }
	[ -d "$_t" ]
}

#############################################################################
## SNAPSHOT ENUMERATION
#############################################################################

## snapshot timestamps of a location, oldest first.
## Backup stores: the APFS snapshots of the store volume, which needs neither
## root nor Full Disk Access (tmutil listbackups would need both).
snap_names() {
	_h="$1"
	_t=$(loc_target "$_h")
	case "$_t" in
		local)
			tmutil listlocalsnapshots /System/Volumes/Data 2>/dev/null |
				sed -nE 's/^com\.apple\.TimeMachine\.([0-9-]+)\.local$/\1/p' | sort
			return 0
			;;
	esac
	is_remote_target "$_t" && { remote_snap_names "$_h"; return 0; }
	_sp=$(loc_store_path "$_h") || return 0
	[ -d "$_sp" ] || return 0
	_dev=$(vol_device "$_sp")
	[ -n "$_dev" ] || return 0
	diskutil apfs listSnapshots "$_dev" 2>/dev/null |
		sed -nE 's/.*com\.apple\.TimeMachine\.([0-9-]+)\.backup.*/\1/p' | sort
	return 0
}

## the APFS snapshot name for a timestamp in a location
snap_apfs_name() {
	case "$(loc_target "$1")" in
		local) printf 'com.apple.TimeMachine.%s.local\n' "$2" ;;
		*)     printf 'com.apple.TimeMachine.%s.backup\n' "$2" ;;
	esac
}

## in-progress / interrupted leftovers at the store root
snap_states() {
	_t=$(loc_target "$1")
	case "$_t" in local) return 0 ;; esac
	is_remote_target "$_t" && return 0
	_t=$(loc_store_path "$1") || return 0
	[ -d "$_t" ] || return 0
	## Only conditions worth reporting. A <ts>.previous directory is NOT one: it
	## is the working copy Time Machine keeps of the last completed backup, to
	## compare the next one against, so it is present after every successful
	## backup and simply moves to the newest. Reporting it as a state made the
	## newest backup look like it was in some peculiar condition.
	for _e in "$_t"/*.inprogress "$_t"/*.interrupted; do
		[ -e "$_e" ] || continue
		_b=$(basename "$_e")
		printf '%s\t%s\n' "${_b%.*}" "${_b##*.}"
	done
	return 0
}

#############################################################################
## THE MANIFEST
##   <store>/backup_manifest.plist is readable on the live store with NO mount:
##   one plutil + one awk gives every snapshot's stats.  It is a flat array
##   alternating date, record, date, record...; the date of a pair is exactly
##   the snapshot's creation instant, which is what the join below uses.
#############################################################################

manifest_parse() {
	_mp="$1"
	[ -f "$_mp/backup_manifest.plist" ] || return 1
	plutil -p "$_mp/backup_manifest.plist" 2>/dev/null | awk '
		function utc_epoch(s,   y, mo, d, h, mi, se, days, era, yoe, doy, doe, a) {
			y  = substr(s, 1, 4) + 0; mo = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0;
			h  = substr(s, 12, 2) + 0; mi = substr(s, 15, 2) + 0; se = substr(s, 18, 2) + 0;
			# days_from_civil (Howard Hinnant): exact, and needs no timezone
			y -= (mo <= 2);
			era = int((y >= 0 ? y : y - 399) / 400);
			yoe = y - era * 400;
			a   = (mo > 2 ? mo - 3 : mo + 9);
			doy = int((153 * a + 2) / 5) + d - 1;
			doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy;
			days = era * 146097 + doe - 719468;
			return days * 86400 + h * 3600 + mi * 60 + se;
		}
		/^  [0-9]+ => [0-9][0-9][0-9][0-9]-/ {
			sub(/^[^>]*=> /, ""); pdate = $0; next
		}
		/^  [0-9]+ => \{/ { inrec = 1; cc = ""; cp = ""; pl = ""; vn = ""; xid = ""; next }
		inrec && /^      "changed" =>/    { sec = "c"; next }
		inrec && /^      "propagated" =>/ { sec = "p"; next }
		inrec && /^        "count" =>/ {
			sub(/^[^>]*=> /, ""); if (sec == "c") cc = $0; next
		}
		inrec && /^        "physicalSize" =>/ {
			sub(/^[^>]*=> /, ""); if (sec == "c") cp = $0; next
		}
		inrec && /^        "logicalSize" =>/ {
			sub(/^[^>]*=> /, ""); if (sec == "p") pl = $0; next
		}
		inrec && /^        "name" =>/ {
			sub(/^[^>]*=> /, ""); gsub(/"/, ""); if (vn == "") vn = $0; next
		}
		inrec && /^    "xid" =>/ {
			sub(/^[^>]*=> /, ""); xid = $0; inrec = 0;
			printf "%d\t%s\t%s\t%s\t%s\t%s\n",
			       utc_epoch(pdate), (cc == "" ? "-" : cc), (cp == "" ? "-" : cp),
			       (pl == "" ? "-" : pl), (vn == "" ? "-" : vn), (xid == "" ? "-" : xid);
			next
		}
	'
	return 0
}

#############################################################################
## THE SNAPSHOT TABLE  (cache is an index; the store is the authority)
##   snapshots.cache:  loc ts epoch id xid files added total unique state vol
#############################################################################

## The snapshot cache is DERIVED data, so it can afford to be strict: anything
## that does not verify is thrown away and rescanned rather than half-read.
##
## The checksum lives in the file's own first line, not beside it, so it is
## swapped atomically together with the content -- a separate checksum file
## would have a window where the two disagree, and several users plus root write
## here. Rows are validated as well: a checksum only proves the file is intact,
## not that what was written made sense.
CACHE_MAGIC="#my-tm-cache 1"

## stdin -> <file>, with an integrity header
cache_write_checked() {
	_cf="$1"
	_body=$(tmp_file cw) || return 1
	cat >"$_body"
	{
		printf '%s %s\n' "$CACHE_MAGIC" "$(md5_file "$_body")"
		cat "$_body"
	} | atomic_write "$_cf"
	_rc=$?
	rm -f "$_body"
	return $_rc
}

## <file> -> its rows on stdout, or nothing at all if it does not verify
cache_read_checked() {
	_cf="$1"
	[ -f "$_cf" ] || return 1
	## exists but unreadable is a permission problem, not a malformed file --
	## say so, or the group silently loses the cache it was meant to share
	if [ ! -r "$_cf" ]; then
		dbg "cannot read $_cf (permission) -- treating the cache as absent"
		return 1
	fi
	_hdr=$(head -n 1 "$_cf" 2>/dev/null)
	case "$_hdr" in
		"$CACHE_MAGIC "*) : ;;
		*)
			## no header at all: an old cache, or something else entirely
			dbg "cache has no integrity header, discarding: $_cf"
			return 1
			;;
	esac
	_want=${_hdr##* }
	_body=$(tmp_file cr) || return 1
	tail -n +2 "$_cf" >"$_body"
	_have=$(md5_file "$_body")
	if [ "$_want" != "$_have" ]; then
		warn "$_cf is damaged (checksum does not match) -- discarding it and reading the store again"
		rm -f "$_body" "$_cf"
		return 1
	fi
	## structurally sound rows only: a bad row would otherwise be shown as a real
	## snapshot, and non-numeric arithmetic aborts the run outright
	awk -F'\t' '
		NF == 11 && $2 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]$/ &&
		$3 ~ /^[0-9]+$/ { print; next }
		{ bad++ }
		END { if (bad > 0) printf "my-tm: %d unusable row(s) ignored\n", bad > "/dev/stderr" }
	' "$_body"
	rm -f "$_body"
	return 0
}

snapshots_cache_file() { printf '%s/snapshots.cache\n' "$(cache_write_dir)"; }

## build the table for one location, live
snapshots_build() {
	_h="$1"
	_uuid=$(loc_uuid "$_h")
	_names=$(snap_names "$_h")
	[ -n "$_names" ] || return 0

	_tmpd=$(tmp_dir snap) || return 1
	## snapshot name -> epoch.  One date(1) per snapshot, and only on a cache
	## miss: BSD date takes a single value per call, and the local-time names
	## cross DST boundaries, so no single offset would be correct.
	while IFS= read -r _ts; do
		[ -n "$_ts" ] || continue
		printf '%s\t%s\n' "$(ts_to_epoch "$_ts")" "$_ts"
	done >"$_tmpd/snaps" <<_EOF
$_names
_EOF

	if [ "$(loc_kind "$_h")" = "local" ]; then
		: >"$_tmpd/manifest"
	else
		_sp=$(loc_store_path "$_h") || _sp=""
		if [ -n "$_sp" ]; then
			manifest_parse "$_sp" >"$_tmpd/manifest" 2>/dev/null || : >"$_tmpd/manifest"
		else
			: >"$_tmpd/manifest"
		fi
	fi
	snap_states "$_h" >"$_tmpd/states" 2>/dev/null || : >"$_tmpd/states"

	awk -F'\t' -v loc="$_h" '
		FILENAME ~ /manifest$/ { mf[$1] = $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6; next }
		FILENAME ~ /states$/   { st[$1] = $2; next }
		FILENAME ~ /snaps$/ {
			ep = $1; ts = $2;
			files = "-"; added = "-"; total = "-"; vol = "-"; xid = "-";
			if (ep in mf) { split(mf[ep], m, "\t");
				files = m[1]; added = m[2]; total = m[3]; vol = m[4]; xid = m[5] }
			state = (ts in st) ? st[ts] : "ok";
			## every field carries a placeholder, never an empty string: tab is
			## an IFS *whitespace* character, so two adjacent tabs would count
			## as ONE delimiter and shift every later column left.
			printf "%s\t%s\t%s\t-\t%s\t%s\t%s\t%s\t-\t%s\t%s\n",
			       loc, ts, ep, xid, files, added, total, state, vol;
		}
	' "$_tmpd/manifest" "$_tmpd/states" "$_tmpd/snaps" |
	while IFS="$(printf '\t')" read -r _l _ts _ep _id _xid _files _added _total _uniq _state _vol; do
		_id=$(snap_id "$_uuid" "$_ts")
		## the manifest names the volume; a local snapshot has no manifest, and
		## the volume it holds is the Data volume either way
		[ "${_vol:--}" = "-" ] && _vol="Data"
		printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
			"$_l" "$_ts" "$_ep" "$_id" "$_xid" "$_files" "$_added" \
			"$_total" "$_uniq" "$_state" "$_vol"
	done
	rm -rf "$_tmpd"
	return 0
}

## ID collisions escalate for the WHOLE colliding set, from the location's own
## snapshot list -- so every machine and every rebuilt cache agrees on lengths.
snapshots_scan() {
	_h="$1"
	_rows=$(snapshots_build "$_h")
	[ -n "$_rows" ] || return 0
	## grow the ID until it is unique inside this location
	_len="$ID_LEN"
	while [ "$_len" -lt 8 ]; do
		_dup=$(printf '%s\n' "$_rows" | awk -F'\t' '{print $4}' | sort | uniq -d | head -n 1)
		[ -z "$_dup" ] && break
		_len=$(( _len + 1 ))
		_uuid=$(loc_uuid "$_h")
		_rows=$(printf '%s\n' "$_rows" | while IFS="$(printf '\t')" read -r a b c d e f g h i j k; do
			d=$(snap_id "$_uuid" "$b" "$_len")
			printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$a" "$b" "$c" "$d" "$e" "$f" "$g" "$h" "$i" "$j" "$k"
		done)
	done
	printf '%s\n' "$_rows"
	return 0
}

## cache-gated table for one location
snapshots_get() {
	_h="$1"
	## A store that is not there cannot be scanned, and its last known table is
	## the only honest answer. Centrally, so every caller agrees: status,
	## ls, -J and resolving an <ID> must not each decide this differently.
	if ! loc_reachable "$_h"; then
		snapshots_cached_only "$_h"
		return 0
	fi
	_cf=$(snapshots_cache_file)
	_fresh=0
	if [ -f "$_cf" ]; then
		_age=$(( $(now_epoch) - $(stat -f '%m' "$_cf" 2>/dev/null || echo 0) ))
		[ "$_age" -lt "$CACHE_TTL" ] && _fresh=1
	fi
	## Local snapshots are purgeable and churn constantly, and listing them is
	## one cheap call -- caching that list only ever produces wrong answers.
	[ "$(loc_kind "$_h")" = "local" ] && _fresh=0

	## For a store that is ALREADY open, enumerating snapshot names is two
	## cheap calls, so the cached set is checked against reality rather than
	## trusted for an hour: Time Machine adds and thins snapshots constantly,
	## and "newest backup" is the number this tool exists to get right. An
	## image is exempt -- validating it would mean attaching it over a share.
	## An image is exempt only while it is NOT attached -- checking it would
	## mean attaching it. Once it is attached (by a command, or by the Mac that
	## backs up into it) the check costs what a disk's does, and a status that
	## shows it without "?" must be showing what is really there.
	if [ "$_fresh" = "1" ] && loc_reachable "$_h" &&
	   { [ "$(loc_kind "$_h")" = "disk" ] ||
	     { [ "$(loc_kind "$_h")" = "image" ] && image_mountpoint "$(loc_target "$_h")" >/dev/null 2>&1; }; }; then
		_live=$(snap_names "$_h" | LC_ALL=C sort)
		_have=$(cache_read_checked "$_cf" 2>/dev/null |
			awk -F'\t' -v l="$_h" '$1 == l {print $2}' | LC_ALL=C sort)
		if [ "$_live" != "$_have" ]; then
			dbg "snapshots: the store no longer matches the cache for '$_h' -- rescanning"
			_fresh=0
		fi
	fi
	## An image that is not attached and has not been written to since its
	## table was read still holds exactly that table, however old the read:
	## asking the bundle is a walk of its file dates, attaching it is minutes.
	if [ "$_fresh" = "0" ] && [ -f "$_cf" ] && [ "$(loc_kind "$_h")" = "image" ] &&
	   ! image_mountpoint "$(loc_target "$_h")" >/dev/null 2>&1 &&
	   image_unchanged_since_read "$(loc_target "$_h")"; then
		dbg "snapshots: '$_h' is unchanged since its table was read -- nothing to attach"
		_fresh=1
	fi
	if [ "$_fresh" = "1" ]; then
		_cached=$(cache_read_checked "$_cf" 2>/dev/null | awk -F'\t' -v l="$_h" '$1 == l')
		if [ -n "$_cached" ]; then
			dbg "snapshots: cache hit for '$_h'"
			printf '%s\n' "$_cached"
			return 0
		fi
	fi
	dbg "snapshots: scanning '$_h'"
	## a second early: a write in the very second the read began still counts
	_t0=$(( $(now_epoch) - 1 ))
	_rows=$(snapshots_scan "$_h")
	[ -n "$_rows" ] || return 0
	snapshots_cache_put "$_h" "$_rows"
	[ "$(loc_kind "$_h")" = "image" ] && image_read_stamp "$(loc_target "$_h")" "$_t0"
	printf '%s\n' "$_rows"
	return 0
}

snapshots_cache_put() {
	_h="$1"; _rows="$2"
	_cf=$(snapshots_cache_file)
	_old=""
	[ -f "$_cf" ] && _old=$(cache_read_checked "$_cf" 2>/dev/null | awk -F'\t' -v l="$_h" '$1 != l')
	{
		[ -n "$_old" ] && printf '%s\n' "$_old"
		printf '%s\n' "$_rows"
	} | cache_write_checked "$_cf" 2>/dev/null || dbg "snapshots cache not writable: $_cf"
	return 0
}

## Rows straight from the cache, never scanning: what status and ls fall
## back to when the disk is not attached. A location that has gone away must
## still report its last known state -- that is the whole point of status.
snapshots_cached_only() {
	for _d in $(cache_read_dirs); do
		[ -f "$_d/snapshots.cache" ] || continue
		cache_read_checked "$_d/snapshots.cache" 2>/dev/null |
			awk -F'\t' -v l="$1" '$1 == l'
	done
	return 0
}

## every location's rows
snapshots_all() {
	_locs=$(locations_all | awk -F'\t' '{print $1}')
	while IFS= read -r _h; do
		[ -n "$_h" ] || continue
		## open it if that is cheap, but never SKIP it: snapshots_get falls back
		## to the last known table, and an <ID> must stay resolvable while its
		## store is away -- otherwise my-tm prints an ID and then denies it.
		loc_open "$_h" >/dev/null 2>&1 || true
		snapshots_get "$_h"
	done <<_EOF
$_locs
_EOF
	return 0
}

#############################################################################
## RESOLVING AN <ID>
##   accepted: full ID, a >=4 char prefix while unambiguous, `latest`, -1..-N,
##   <handle>@<date-prefix>
#############################################################################

## emits: loc <TAB> ts <TAB> id       (and fails with a message on the CLI)
resolve_id() {
	_w="$1"; _scope="${2:-}"
	_rows=""
	if [ -n "$_scope" ]; then
		_rows=$(snapshots_get "$_scope")
	else
		_rows=$(snapshots_all)
	fi
	[ -n "$_rows" ] || return 1

	case "$_w" in
		latest)
			printf '%s\n' "$_rows" | sort -t"$(printf '\t')" -k3,3n | tail -n 1 |
				awk -F'\t' '{printf "%s\t%s\t%s\n", $1, $2, $4}'
			return 0
			;;
		-[0-9]*)
			_n="${_w#-}"
			printf '%s\n' "$_rows" | sort -t"$(printf '\t')" -k3,3nr | sed -n "${_n}p" |
				awk -F'\t' '{printf "%s\t%s\t%s\n", $1, $2, $4}'
			return 0
			;;
		*@*)
			_lh="${_w%%@*}"; _dp="${_w#*@}"
			printf '%s\n' "$_rows" | awk -F'\t' -v l="$_lh" -v d="$_dp" \
				'$1 == l && index($2, d) == 1 {printf "%s\t%s\t%s\n", $1, $2, $4; exit}'
			return 0
			;;
	esac

	_hits=$(printf '%s\n' "$_rows" | awk -F'\t' -v w="$_w" '$4 == w {printf "%s\t%s\t%s\n", $1, $2, $4}')
	if [ -z "$_hits" ] && [ "${#_w}" -ge 4 ]; then
		_hits=$(printf '%s\n' "$_rows" | awk -F'\t' -v w="$_w" \
			'index($4, w) == 1 {printf "%s\t%s\t%s\n", $1, $2, $4}')
	fi
	_n=$(printf '%s\n' "$_hits" | count_lines)
	case "$_n" in
		0) return 1 ;;
		1) printf '%s\n' "$_hits"; return 0 ;;
		*)
			warn "$_w: ambiguous, matches $_n snapshots:"
			printf '%s\n' "$_hits" | awk -F'\t' '{printf "       %s@%s  (%s)\n", $1, $3, $2}' >&2
			exit 1
			;;
	esac
}

## the friendly "it is gone" message the design asks for
snapshot_gone() {
	warn "$1: no such snapshot. Try: $US ls"
	exit 1
}

#############################################################################
## MOUNTS
##   Real mountpoints live under $MOUNT_ROOT/.mnt/<loc>/<ts>/ ; the browsable
##   tree /tm/<loc>/<ts>/<vol> is a symlink into it.  That is what keeps the
##   layout uniform: a backup-store snapshot mounts with an inner <ts>.backup/
##   wrapper, a local one does not, and neither shape reaches the user.
#############################################################################

## Where an image is attached right now, if it is attached at all -- by us or
## by anyone else. hdiutil knows; the mount table alone does not say which
## volume came from which image.
image_mountpoint() {
	_mp=$(images_attached | awk -F'\t' -v img="$1" '$1 == img && !f { print $2; f = 1 }')
	[ -n "$_mp" ] || return 1
	printf '%s\n' "$_mp"
	return 0
}

## Every image attached right now that has a mounted volume:
## image-path <TAB> mount-point, one line each
images_attached() {
	_ia=$(tmp_file hdi) || return 1
	hdiutil info -plist >"$_ia" 2>/dev/null || { rm -f "$_ia"; return 1; }
	plutil -p "$_ia" 2>/dev/null | awk '
		/"image-path" =>/ { p = $0; sub(/^[^>]*=> /, "", p); gsub(/"/, "", p); f = 0 }
		/"mount-point" =>/ && p != "" && !f { m = $0; sub(/^[^>]*=> /, "", m);
		                    gsub(/"/, "", m); printf "%s\t%s\n", p, m; f = 1 }'
	rm -f "$_ia"
	return 0
}

## Where a Network destination's store is readable right now, if it is: Time
## Machine mounts the share (smb://me@host/share is "//me@host/share on <dir>")
## and attaches the sparsebundle inside it, and the bundle's volume holds the
## snapshots. tmutil names neither -- a Network destination has no "Mount
## Point:" line, even mid-backup. Read-only: nothing is mounted or attached here.
network_store_mountpoint() {
	_ns_share=$(mount_table | awk -v s="${1#*:}" '
		index($0, s " on ") == 1 && !f { r = substr($0, length(s) + 5);
		                                 j = index(r, " ("); print substr(r, 1, j - 1); f = 1 }')
	[ -n "$_ns_share" ] || return 1
	_ns_mp=$(images_attached | awk -F'\t' -v d="$_ns_share/" 'index($1, d) == 1 && !f { print $2; f = 1 }')
	[ -n "$_ns_mp" ] || return 1
	printf '%s\n' "$_ns_mp"
	return 0
}

## The volume a path sits on, and how it is mounted: "<mountpoint> <TAB> <type>".
## The longest mountpoint that prefixes the path wins, or / would match anything.
path_volume() {
	mount_table | LC_ALL=C awk -v p="$1/" '
		{ i = index($0, " on "); if (i == 0) next
		  r = substr($0, i + 4); j = index(r, " ("); if (j == 0) next
		  m = substr(r, 1, j - 1)
		  t = substr(r, j + 2); k = index(t, ","); if (k > 0) t = substr(t, 1, k - 1)
		  pre = (m == "/" ? "/" : m "/")
		  if (index(p, pre) == 1 && length(m) >= length(best)) { best = m; bt = t } }
		END { if (best != "") printf "%s\t%s\n", best, bt }'
}

## What kind of disk an image sits on: ssd | hdd | network | unknown. What it
## costs to attach is decided here -- a spinning disk seeks for every piece of
## APFS metadata in the image, and there are thousands of them.
image_media() {
	_imm_v=$(path_volume "$1")
	[ -n "$_imm_v" ] || { printf 'unknown\n'; return 0; }
	case "${_imm_v#*"$(printf '\t')"}" in
		smbfs|afpfs|nfs|webdav|ftp) printf 'network\n'; return 0 ;;
	esac
	_imm_d=$(vol_device "${_imm_v%%"$(printf '\t')"*}" 2>/dev/null)
	[ -n "$_imm_d" ] || { printf 'unknown\n'; return 0; }
	case "$(diskutil info "$_imm_d" 2>/dev/null |
			LC_ALL=C awk -F: '/Solid State/ {gsub(/[^A-Za-z]/, "", $2); print tolower($2); exit}')" in
		yes) printf 'ssd\n' ;;
		no)  printf 'hdd\n' ;;
		*)   printf 'unknown\n' ;;
	esac
}

media_phrase() {
	case "$1" in
		ssd)     printf 'an SSD\n' ;;
		hdd)     printf 'a spinning disk\n' ;;
		network) printf 'a network share\n' ;;
		*)       printf 'this disk\n' ;;
	esac
}

## How much of a sparsebundle is really there: the bands that exist, times the
## band size its Info.plist declares. The plist's own "size" is the capacity
## the image may grow to (11.4T for a 4.2T store), which would estimate wildly.
## Reading the band NAMES only -- no stat per file -- so this stays a directory
## read; it still costs seconds on a spinning disk, so it is asked for once an
## attach is already slow, never on the fast path.
image_bytes() {
	_ib_bs=$(plutil -p "$1/Info.plist" 2>/dev/null |
		LC_ALL=C awk -F'=>' '/"band-size"/ {gsub(/[^0-9]/, "", $2); print $2; exit}')
	[ -n "$_ib_bs" ] || return 1
	# shellcheck disable=SC2012  # names only, no stat per file: that is the point
	_ib_n=$(ls -f "$1/bands" 2>/dev/null |
		LC_ALL=C awk '$0 != "." && $0 != ".." && length($0) > 0 {n++} END {print n + 0}')
	[ "${_ib_n:-0}" -gt 0 ] || return 1
	printf '%s\n' "$(( _ib_n * _ib_bs ))"
}

## Where the last attach of an image recorded what it really cost.
attach_record_file() { printf '%s/attach.%s\n' "$(cache_write_dir)" "$(slug "$1")"; }

## Remember it: seconds and the size it was for, so the next estimate is this
## machine's own measurement rather than a rate from somewhere else.
attach_record() {               # <img> <seconds> <bytes>
	[ "${2:-0}" -gt 0 ] || return 0
	[ "${3:-0}" -gt 0 ] || return 0
	need_dir "$(cache_write_dir)" || return 0
	printf '%s\t%s\t%s\n' "$2" "$3" "$(now_epoch)" >"$(attach_record_file "$1")" 2>/dev/null
	return 0
}

## What the last attach of THIS image really cost, scaled to the size it is
## now: "<seconds>". A rate per TB would round the measurement away -- 400s
## came back as 399 -- so the measured seconds are carried, not a rate.
attach_measured() {             # <img> <bytes-now>
	_am_f=$(attach_record_file "$1")
	[ -f "$_am_f" ] || return 1
	LC_ALL=C awk -F'\t' -v now="${2:-0}" '
		$1 > 0 && $2 > 0 {
			if (now <= 0 || now == $2) s = $1
			else s = int(($1 * now + $2 / 2) / $2)
			if (s < 1) s = 1
			print s; f = 1; exit
		}
		END { exit(f ? 0 : 1) }' "$_am_f"
}

## Time Machine keeps the list of what an image holds BESIDE the image, in the
## bundle: reading it needs no attach, and it is the list an attach finds --
## a thinned snapshot is gone from it too. "<handle> TAB <snapshot> TAB
## <epoch>", one per snapshot; 1 when the bundle has none or it is unreadable.
image_history() {               # <handle> <img>
	_ih_f="$2/com.apple.TimeMachine.SnapshotHistory.plist"
	[ -r "$_ih_f" ] || return 1
	_ih_rows=$(plutil -convert xml1 -o - "$_ih_f" 2>/dev/null | LC_ALL=C awk -v h="$1" '
		## "2025-09-26T06:33:07Z" -> epoch, by calendar arithmetic: awk has no
		## portable mktime, and a date(1) per snapshot is a fork per row
		function epoch(s,    y, m, d, era, yoe, doy, doe) {
			y = substr(s, 1, 4) + 0; m = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0
			if (m <= 2) y--
			era = int(y / 400); yoe = y - era * 400
			doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
			doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
			return (era * 146097 + doe - 719468) * 86400 + \
				substr(s, 12, 2) * 3600 + substr(s, 15, 2) * 60 + substr(s, 18, 2)
		}
		function inner(s, tag) { sub(".*<" tag ">", "", s); sub("</" tag ">.*", "", s); return s }
		/<key>/ { k = inner($0, "key"); next }
		/<date>/ && k == "com.apple.backupd.SnapshotCompletionDate" { dt = inner($0, "date") }
		/<string>/ && k == "com.apple.backupd.SnapshotName" { n = inner($0, "string"); sub(/[.]backup$/, "", n) }
		/<\/dict>/ {
			if (n ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]$/ &&
			    dt ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/)
				printf "%s\t%s\t%d\n", h, n, epoch(dt)
			n = ""; dt = ""
		}')
	[ -n "$_ih_rows" ] || return 1
	printf '%s\n' "$_ih_rows"
}

## When an image's table was read: a file per image whose date is the moment
## the read BEGAN. A write to the bundle after it is a backup, a thinning or a
## repair; a bundle with none still holds exactly that table, however old the
## read. my-tm attaches -readonly, so its own reads never count as a write.
image_read_stamp() {            # <img> <epoch the read began>
	need_dir "$(cache_write_dir)" || return 0
	touch -t "$(date -j -f '%s' "$2" '+%Y%m%d%H%M.%S')" \
		"$(cache_write_dir)/read.$(slug "$1")" 2>/dev/null
	return 0
}

## Every read that was recorded must still hold: a write after ANY of them
## may be missing from the rows it produced.
image_unchanged_since_read() {  # <img>
	_iu_n=0
	for _iu_d in $(cache_read_dirs); do
		_iu_st="$_iu_d/read.$(slug "$1")"
		[ -f "$_iu_st" ] || continue
		_iu_new=$(find "$1" -newer "$_iu_st" -print -quit 2>/dev/null) || return 1
		[ -z "$_iu_new" ] || return 1
		_iu_n=$(( _iu_n + 1 ))
	done
	[ "$_iu_n" -gt 0 ]
}

## What Time Machine last said about a backup INTO this image, from the
## Results.plist it keeps beside it -- nothing unless that says Running. The
## age is the last sign of life: the report, or a band written after it. A
## Running with none for INTERRUPTED_AFTER stopped without saying so -- the Mac
## slept, the share went away.
image_running() {               # <img>
	_ir_f="$1/com.apple.TimeMachine.Results.plist"
	[ -r "$_ir_f" ] || return 1
	case "$(plutil -extract Running raw -o - "$_ir_f" 2>/dev/null)" in
		1|true) : ;;
		*) return 1 ;;
	esac
	_ir_pct=$(plutil -extract Progress.Percent raw -o - "$_ir_f" 2>/dev/null |
		awk '$1 + 0 > 0 {printf " %d%%", $1 * 100}')
	_ir_m=$(stat -f '%m' "$_ir_f" 2>/dev/null) || return 1
	# shellcheck disable=SC2012  # band names are hex digits; ls -t is the cheap newest
	_ir_b=$(ls -t "$1/bands" 2>/dev/null | head -n 1)
	if [ -n "$_ir_b" ] && _ir_bm=$(stat -f '%m' "$1/bands/$_ir_b" 2>/dev/null) &&
	   [ "$_ir_bm" -gt "$_ir_m" ]; then
		_ir_m=$_ir_bm
	fi
	_ir_age=$(( $(now_epoch) - _ir_m ))
	_ir_lim=$(parse_interval "$INTERRUPTED_AFTER") || _ir_lim=3600
	if [ "$_ir_age" -gt "$_ir_lim" ]; then
		printf 'Running%s (since %s! interrupted ?)\n' "$_ir_pct" "$(human_age "$_ir_age")"
	else
		printf 'Running%s (since %s)\n' "$_ir_pct" "$(human_age "$_ir_age")"
	fi
}

## How long this attach should take: "<seconds> <TAB> <bytes> <TAB> <media>
## <TAB> measured|rate". Empty when the size cannot be read, because an
## estimate with nothing behind it is a made-up number.
attach_estimate() {
	_aes_b=$(image_bytes "$1") || return 1
	_aes_m=$(image_media "$1")
	if _aes_s=$(attach_measured "$1" "$_aes_b"); then
		_aes_how="measured"
	else
		_aes_how="rate"
		case "$_aes_m" in
			ssd) _aes_r="${ATTACH_SECONDS_PER_TB_SSD:-8}" ;;
			*)   _aes_r="${ATTACH_SECONDS_PER_TB_HDD:-38}" ;;
		esac
		[ "${_aes_r:-0}" -gt 0 ] || return 1
		## bytes x seconds-per-TB / 1 TB; a 12 TB image at 38 s/TB is 4.6e14,
		## well inside what the shell's arithmetic holds
		_aes_s=$(( _aes_b * _aes_r / 1000000000000 ))
		[ "$_aes_s" -gt 0 ] || _aes_s=1
	fi
	printf '%s\t%s\t%s\t%s\n' "$_aes_s" "$_aes_b" "$_aes_m" "$_aes_how"
	return 0
}

## 157 -> 2m37s, 45 -> 45s: an estimate nobody has to convert in their head.
human_secs() {
	awk -v s="${1:-0}" 'BEGIN{
		if (s < 60) { printf "%ds\n", s; exit }
		if (s < 3600) { printf "%dm%02ds\n", int(s/60), s % 60; exit }
		printf "%dh%02dm\n", int(s/3600), int((s % 3600) / 60);
	}'
}

## Attach read-only, always: a Time Machine sparsebundle belongs to the Mac
## that backs up into it, and a writable attach could collide with it.
## Read-only also means no fsck and no risk to the backup.
image_attach() {
	_img="$1"
	if _mp=$(image_mountpoint "$_img"); then
		dbg "$_img is already attached at $_mp -- reusing it"
		image_touch "$_img" "$_mp"
		printf '%s\n' "$_mp"
		return 0
	fi
	## One attach at a time per image. Two runs asking at once start two
	## hdiutil attaches of the SAME sparsebundle, which then compete and take
	## longer than either alone -- six were found queued on one store, none of
	## them finished. The second run waits for the first and uses its result.
	_att_lock="$MOUNT_ROOT/.attaching.$(slug "$_img")"
	_att_w0=$(now_epoch)
	_att_noown=0
	_att_orph=$(parse_interval "${ATTACH_LOCK_ORPHAN:-20s}") || _att_orph=20
	_att_max=$(parse_interval "${ATTACH_LOCK_MAX_WAIT:-30m}") || _att_max=1800
	_att_quiet=$(parse_interval "${ATTACH_QUIET:-6s}") || _att_quiet=6
	_att_poll=$(parse_interval "${ATTACH_POLL:-2s}") || _att_poll=2
	[ "$_att_poll" -ge 1 ] || _att_poll=1
	while ! mkdir "$_att_lock" 2>/dev/null; do
		_att_own=$(cat "$_att_lock/owner" 2>/dev/null)
		if [ -n "$_att_own" ] && ! kill -0 "$_att_own" 2>/dev/null; then
			## the owner is PROVEN gone, so the lock is this run's to take
			warn "an interrupted run left the attach lock for $(basename "$_img") -- taking it over"
			rm -f "$_att_lock/owner"; rmdir "$_att_lock" 2>/dev/null
			continue
		fi
		if [ -z "$_att_own" ]; then
			## No owner yet is NOT a dead owner: the run that just made this
			## directory has not written its pid. Breaking it on sight made two
			## runs break each other's lock in a tight loop, for ever -- seen on
			## ada, several runs at 100% CPU and a status that never returned.
			## Only a lock that stays owner-less is taken over, and said out loud.
			_att_noown=$(( _att_noown + _att_poll ))
			if [ "$_att_noown" -ge "$_att_orph" ]; then
				warn "the attach lock for $(basename "$_img") has had no owner for ${_att_noown}s -- taking it over"
				rm -f "$_att_lock/owner"; rmdir "$_att_lock" 2>/dev/null
				_att_noown=0
				continue
			fi
		else
			_att_noown=0
		fi
		if _mp=$(image_mountpoint "$_img"); then
			msg "$(basename "$_img") was attached by another run after $(( $(now_epoch) - _att_w0 ))s"
			image_touch "$_img" "$_mp"
			printf '%s\n' "$_mp"
			return 0
		fi
		_att_waited=$(( $(now_epoch) - _att_w0 ))
		[ "$_att_waited" -ge "$_att_max" ] &&
			err "waited $(human_secs "$_att_waited") for another run to attach $(basename "$_img") and it never finished (ATTACH_LOCK_MAX_WAIT) -- check for a stuck hdiutil, or remove $_att_lock"
		[ "$_att_waited" -ge "$_att_quiet" ] &&
			minor "another run is attaching $(basename "$_img"), ${_att_waited}s so far -- waiting for it"
		sleep "$_att_poll"
	done
	printf '%s\n' "$$" >"$_att_lock/owner" 2>/dev/null
	printf '%s\n' "$_att_lock" >"$ATTACH_LOCKFILE" 2>/dev/null
	## The run we waited for may have finished attaching it: check again now
	## that the lock is ours, or waiting would end in a second attach anyway.
	if _mp=$(image_mountpoint "$_img"); then
		attach_unlock "$_att_lock"
		msg "$(basename "$_img") was attached by another run after $(( $(now_epoch) - _att_w0 ))s"
		image_touch "$_img" "$_mp"
		printf '%s\n' "$_mp"
		return 0
	fi

	_pl=$(tmp_file att) || { attach_unlock "$_att_lock"; return 1; }
	run_echo hdiutil attach -readonly -nobrowse -noverify -noautofsck "$_img"
	why "read-only, so it cannot collide with the Mac that backs up into it"
	## Attaching a big sparsebundle takes minutes -- on a spinning disk as
	## much as over a share, because the cost is a seek for every piece of
	## APFS metadata in the image -- and hdiutil says NOTHING while it does:
	## -puppetstrings emits no progress for an attach with -noverify
	## (measured -- the man page's "indeterminate" case), so there is no
	## percentage to report and pretending otherwise would be a made-up
	## number. What IS true is how long it has been going and what an attach
	## of this image, on this disk, has cost before, so say those -- and only
	## once it is slow enough to worry about, so a fast attach stays silent.
	## These lines go to STDERR like every other progress line: this function
	## is called inside $(...) for the path it prints.
	hdiutil attach -readonly -nobrowse -noverify -noautofsck -plist "$_img" \
			>"$_pl" 2>/dev/null &
	_att_pid=$!
	## so the run's cleanup can stop it: hdiutil outlives its parent otherwise
	printf '%s\n' "$_att_pid" >"$ATTACH_PIDFILE" 2>/dev/null
	_att_t0=$(now_epoch)
	_att_said=0
	_att_n=0
	while kill -0 "$_att_pid" 2>/dev/null; do
		sleep "$_att_poll"
		_att_el=$(( $(now_epoch) - _att_t0 ))
		[ "$_att_el" -lt "$_att_quiet" ] && continue
		if [ "$_att_said" = "0" ]; then
			## asked for HERE, not before the attach: reading the band names
			## costs seconds on the very disk that makes an attach slow
			_att_est=""; _att_ez=""
			if _att_e=$(attach_estimate "$_img"); then
				_att_est=$(printf '%s' "$_att_e" | awk -F'\t' '{print $1}')
				_att_ez=$(printf '%s' "$_att_e" | awk -F'\t' '{print $2}')
				_att_em=$(printf '%s' "$_att_e" | awk -F'\t' '{print $3}')
				_att_eh=$(printf '%s' "$_att_e" | awk -F'\t' '{print $4}')
				msg "attaching $(basename "$_img") -- $(human_bytes "$_att_ez") on $(media_phrase "$_att_em"), about $(human_secs "$_att_est")"
				if [ "$_att_eh" = "measured" ]; then
					why "that is what the last attach of this image here cost"
				else
					why "at ${ATTACH_SECONDS_PER_TB_HDD:-38}s per TB for a spinning disk (ATTACH_SECONDS_PER_TB_*); the next one goes by what this attach really takes"
				fi
			else
				msg "attaching $(basename "$_img") -- this can take minutes"
			fi
			_att_said=1; _att_n=1
			_att_next=$(( _att_el + $(attach_gap "$_att_n") ))
		elif [ "$_att_el" -ge "$_att_next" ]; then
			if attach_says_more "$_att_n"; then
				if [ -n "$_att_est" ]; then
					minor "still attaching, ${_att_el}s of about $(human_secs "$_att_est")"
				else
					minor "still attaching, ${_att_el}s so far"
				fi
				_att_n=$(( _att_n + 1 ))
			fi
			_att_next=$(( _att_el + $(attach_gap "$_att_n") ))
		fi
	done
	_att_rc=0
	wait "$_att_pid" || _att_rc=1
	rm -f "$ATTACH_PIDFILE"
	if [ "$_att_rc" != "0" ]; then
		rm -f "$_pl"
		attach_unlock "$_att_lock"
		[ "$_att_said" = "1" ] && warn "attach of $(basename "$_img") failed after $(( $(now_epoch) - _att_t0 ))s"
		return 1
	fi
	_att_took=$(( $(now_epoch) - _att_t0 ))
	[ "$_att_said" = "1" ] && msg "attached $(basename "$_img") after ${_att_took}s"
	## what it really cost, so the next estimate is this machine's own number
	[ -n "${_att_ez:-}" ] && attach_record "$_img" "$_att_took" "$_att_ez"
	_mp=$(plutil -p "$_pl" 2>/dev/null |
		awk '/"mount-point" =>/ && !f { m = $0; sub(/^[^>]*=> /, "", m);
		                                gsub(/"/, "", m); print m; f = 1 }')
	rm -f "$_pl"
	attach_unlock "$_att_lock"
	[ -n "$_mp" ] || return 1
	image_touch "$_img" "$_mp"
	printf '%s\n' "$_mp"
	return 0
}

attach_unlock() {
	[ -n "${1:-}" ] || return 0
	rm -f "$1/owner"
	rmdir "$1" 2>/dev/null
	## handed back: nothing left for this run's cleanup to release
	[ "$(cat "${ATTACH_LOCKFILE:-/nonexistent}" 2>/dev/null)" = "$1" ] && rm -f "$ATTACH_LOCKFILE"
	return 0
}

## The gap before the next "still attaching" line, given how many have been
## printed: 15 s for the first four, then 30, then 60, then 120 -- doubling
## every four, so a ten-minute attach stays audible without filling the screen.
attach_gap() {
	_ag_g=15; _ag_i=4
	while [ "${1:-0}" -ge "$_ag_i" ]; do
		_ag_g=$(( _ag_g * 2 )); _ag_i=$(( _ag_i + 4 ))
	done
	printf '%s\n' "$_ag_g"
}

## A daemon's progress goes to a log nobody is watching while it waits, so it
## says this three times and then gets on with it. A person watching gets the
## whole series -- they are the one deciding whether to keep waiting.
attach_says_more() {
	[ "$BACKGROUND_JOB" = "1" ] || return 0
	[ "${1:-0}" -lt 3 ]
}

## Record the attach, or push its grace period out again because it was just
## used. Attaching a sparsebundle over a share costs minutes, so detaching the
## moment one command ends makes the next command pay it all over again.
image_touch() {
	_img="$1"; _mp="$2"
	mount_record_add "-" "image:$_img" "$_mp" "${IMAGE_GRACE:-600}" "image"
	return 0
}

## Detach only images WE attached, and only after the snapshots mounted
## inside them are gone -- an image with a live mount inside it is busy.
## Images are NOT detached when a command ends: they are recorded with a grace
## period and released by the sweep, so a series of commands against a network
## store pays the attach once instead of once each.
cleanup_images() {
	rm -f "${TRANSIENT_IMAGES:-}"
	return 0
}

## Adopt an image that is attached but unrecorded.
##
## The sweep can only release what it has a record of, so an attach left behind
## by a killed run would stay attached for good. Anything attached that belongs
## to a location my-tm knows is taken over here and given the usual grace, so
## the ordinary machinery ends up releasing it.
images_adopt_orphans() {
	_locs=$(locations_all | awk -F'\t' '{print $1}')
	while IFS= read -r _ih; do
		[ -n "$_ih" ] || continue
		[ "$(loc_kind "$_ih")" = "image" ] || continue
		_ib=$(loc_target "$_ih")
		_imp=$(image_mountpoint "$_ib" 2>/dev/null) || continue
		[ -n "$_imp" ] || continue
		if mounts_read_all | awk -F'\t' -v m="$_imp" '$3 == m {f = 1} END {exit(f ? 0 : 1)}'; then
			continue
		fi
		dbg "adopting an untracked attach of $_ib at $_imp"
		image_touch "$_ib" "$_imp"
	done <<_EOF
$_locs
_EOF
	return 0
}

## detach one, on behalf of the sweep
image_detach() {
	run_echo hdiutil detach "$1"
	hdiutil detach "$1" -quiet >/dev/null 2>&1 ||
		hdiutil detach "$1" -force -quiet >/dev/null 2>&1
}

mnt_private_root() { printf '%s/.mnt\n' "$MOUNT_ROOT"; }
mnt_point_for()    { printf '%s/.mnt/%s/%s\n' "$MOUNT_ROOT" "$1" "$2"; }

## Given where a snapshot IS mounted, the directory holding the volume files.
## A backup-store snapshot carries an inner <ts>.backup/<vol> wrapper; a local
## one is the volume root itself, so its mountpoint already ends in the volume
## name -- ours by construction, and macOS's own by its layout.
snap_volume_root_at() {
	_mp="$1"; _l="$2"; _t="$3"; _v="$4"
	if [ "$(loc_target "$_l")" = "local" ]; then
		case "$_mp" in
			*/"$_v") printf '%s\n' "$_mp" ;;
			*)       printf '%s/%s\n' "$_mp" "$_v" ;;
		esac
	else
		printf '%s/%s.backup/%s\n' "$_mp" "$_t" "$_v"
	fi
	return 0
}

## Where WE would put it -- the stable path the /tm tree points at, whether or
## not anything is mounted right now.
mnt_volume_path_expected() {
	snap_volume_root_at "$(mnt_point_for "$1" "$2")" "$1" "$2" "$3"
}

## Where the files can be read RIGHT NOW: a snapshot macOS has already mounted
## somewhere of its own accord is read there, because a second mount_apfs of
## the same snapshot fails with "Resource busy".
mnt_volume_path() {
	_live=$(mount_table_find_snapshot "$(snap_apfs_name "$1" "$2")")
	if [ -n "$_live" ]; then
		snap_volume_root_at "$_live" "$1" "$2" "$3"
	else
		mnt_volume_path_expected "$1" "$2" "$3"
	fi
	return 0
}

## Where a given APFS snapshot is mounted, if it is mounted at all (anywhere).
mount_table_find_snapshot() {
	mount | awk -v s="$1@" 'index($0, s) == 1 && !f {
			i = index($0, " on "); r = substr($0, i + 4);
			j = index(r, " ("); print substr(r, 1, j - 1); f = 1
		}'
}

## macOS mounts /var through a symlink to /private/var, and mount(8) prints the
## /private form while my-tm's own paths are the /var one. The same place, two
## spellings -- so a plain string compare answers "not mounted" about a mount
## that is plainly there. That is not a near miss: snap_umount takes the
## not-mounted branch, DROPS THE RECORD for a snapshot it never released, and
## returns success. The mount then leaks with nothing left to say it exists,
## pinned against Time Machine's thinning. Seen on horse 2026-09-16.
## Both spellings are compared, everywhere a mountpoint is looked up.
mount_table_alt() {
	case "$1" in
		/private/*) printf '%s\n' "${1#/private}" ;;
		*) printf '/private%s\n' "$1" ;;
	esac
}

## mount(8), or the table the suite points at
mount_table() {
	if [ -n "$MOUNT_TABLE_FILE" ]; then cat "$MOUNT_TABLE_FILE"; else mount 2>/dev/null; fi
}

mount_table_has() {
	mount_table | awk -v p="$1" -v q="$(mount_table_alt "$1")" '
		index($0, " on " p " (") > 0 || index($0, " on " q " (") > 0 { f = 1 }
		END { exit(f ? 0 : 1) }'
}

## mounted | unmounted | absent -- the three states a destination volume can
## be in, which need three different things said about them
volume_state() {
	_i=$(diskutil info "$1" 2>/dev/null)
	if [ -z "$_i" ] || printf '%s' "$_i" | grep -q "Could not find disk"; then
		printf 'absent\n'
	elif printf '%s' "$_i" | grep -qE '^ *Mounted: *Yes'; then
		printf 'mounted\n'
	else
		printf 'unmounted\n'
	fi
	return 0
}

## Make a location readable if that is cheaply possible. A destination that
## is attached but not mounted is invisible to every read in here, and the
## answer "no backups" would be a lie. Mount it, and remember that WE did,
## so it goes back exactly as it was found.
## Mount points of network filesystems, one per line. The mount table needs no
## Full Disk Access, so a job can read it even where it cannot look inside.
network_mounts() {
	if [ -n "$MOUNT_TABLE_FILE" ]; then cat "$MOUNT_TABLE_FILE"; else mount 2>/dev/null; fi |
		awk '{
			if (!match($0, / on .* \(/)) next
			mp = substr($0, RSTART + 4, RLENGTH - 6)
			fs = substr($0, RSTART + RLENGTH); sub(/[,)].*/, "", fs)
			if (fs ~ /^(smbfs|nfs|afpfs|webdav|cifs|ftp)$/) print mp
		}'
}

## Is this path on a network volume? Matched on whole path components, so
## /Volumes/share does not claim /Volumes/shareX.
## the network mount point a path sits on, if any -- matched on whole path
## components, so /Volumes/tm2 is not "inside" /Volumes/tm
network_volume_of() {
	_nv_p="$1"
	while IFS= read -r _nv_mp; do
		[ -n "$_nv_mp" ] || continue
		case "$_nv_p/" in "$_nv_mp"/*) printf '%s\n' "$_nv_mp"; return 0 ;; esac
	done <<_EOF
$(network_mounts)
_EOF
	return 1
}

path_on_network_volume() { network_volume_of "$1" >/dev/null 2>&1; }

## the host a share comes from, as the mount table spells it:
##   //me@ada/tm on /Volumes/timeMachine (smbfs, ...)  -> ada
##   ada:/export on /Volumes/x (nfs, ...)              -> ada
network_mount_host() {
	if [ -n "$MOUNT_TABLE_FILE" ]; then cat "$MOUNT_TABLE_FILE"; else mount 2>/dev/null; fi |
		awk -v mp="${1:-}" '{
			if (!match($0, / on .* \(/)) next
			m = substr($0, RSTART + 4, RLENGTH - 6)
			if (m != mp) next
			src = $1
			sub(/^\/\//, "", src)
			sub(/^[^@\/]*@/, "", src)
			sub(/[\/:].*$/, "", src)
			if (src != "" && !f) { print src; f = 1 }
		}'
}

## Is LOCATION on a network volume the jobs cannot see into? Reading a share
## needs Full Disk Access, so without it a job finds an empty directory where a
## store is -- worth saying once, rather than reporting the location as gone.
## Nothing gates a command a person runs, and nothing gates RELEASING a mount:
## the sweep does not come through here. Call it in a subshell: loc_target sets
## the same scratch variables its callers use.
jobs_blind_on() {
	[ "${JOBS_RUN_WITH_FULL_DISK_ACCESS:-0}" = "1" ] && return 1
	_jb_t=$(loc_target "$1" 2>/dev/null) || return 1
	case "$_jb_t" in local) return 1 ;; esac
	is_remote_target "$_jb_t" && return 1
	path_on_network_volume "$_jb_t"
}

loc_open() {
	_h="$1"
	_t=$(loc_target "$_h")
	case "$_t" in local) return 0 ;; esac
	is_remote_target "$_t" && return 0
	[ -d "$_t" ] && return 0
	[ "${AUTO_MOUNT_DESTINATIONS:-1}" = "1" ] || return 1
	if [ "$BACKGROUND_JOB" = "1" ] && loc_is_quiet "$_h"; then
		dbg "$_h is quiet (POST_BACKUP put it to sleep) -- not waking it for a daemon"
		return 1
	fi
	_name=$(basename "$_t")
	[ "$(volume_state "$_name")" = "unmounted" ] || return 1
	msg "'$_name' is attached but not mounted -- mounting it"
	why "and unmounting it again when this command is done, so it is left as it was found"
	if ! run_traced diskutil mount "$_name" >/dev/null 2>&1; then
		warn "could not mount $_name -- it will not be searched"
		return 1
	fi
	printf '%s\n' "$_name" >>"$TRANSIENT_VOLUMES"
	return 0
}

## usable now? -- opening it first if that is what it takes
loc_ready() {
	loc_open "$1"
	loc_reachable "$1"
}

## Put back only what we mounted; anything already mounted is left alone.
## Runs AFTER the snapshot mounts are released -- a volume with a snapshot
## still mounted inside it is busy.
cleanup_volumes() {
	[ -f "${TRANSIENT_VOLUMES:-}" ] || return 0
	while IFS= read -r _v; do
		[ -n "$_v" ] || continue
		if run_traced diskutil unmount "$_v" >/dev/null 2>&1; then
			dbg "unmounted $_v again, as it was found"
		else
			warn "could not unmount $_v again -- it was not mounted before this ran"
		fi
	done <"$TRANSIENT_VOLUMES"
	rm -f "$TRANSIENT_VOLUMES"
	return 0
}

## How much of the store is actually in use, sampled over time.
##
## Ground truth from df, unlike ADDED which is Time Machine's own accounting.
## What it CANNOT give is "what would deleting this snapshot free": that is a
## property of the CURRENT snapshot set, not of history -- blocks become shared
## when the next backup keeps them, and exclusive again when a neighbour is
## deleted. What it does give is growth, thinning and a capacity forecast, and
## those need a series -- so sampling starts early and cheaply.
## Sampled on BACKUP EVENTS, not on a clock: one sample per change means each
## delta is exactly one backup's (or one thinning's) worth, which a fixed
## interval cannot promise -- backups get missed, and sampling four times an
## hour between them only adds rows that say nothing. USAGE_SAMPLE_INTERVAL is
## just a slow heartbeat for drift that no snapshot change explains.
##   epoch <TAB> used <TAB> avail <TAB> snapshots <TAB> newest
usage_sample() {
	_h="$1"
	[ "$(loc_kind "$_h")" = "disk" ] || return 0
	loc_reachable "$_h" || return 0
	_f="$(cache_write_dir)/usage.$_h.tsv"
	_now=$(now_epoch)

	_rows=$(snapshots_cached_only "$_h")
	_n=$(printf '%s\n' "$_rows" | count_lines)
	_newest=$(printf '%s\n' "$_rows" | sort -t"$(printf '\t')" -k3,3n |
		tail -n 1 | awk -F'\t' '{print $2}')
	[ -n "$_newest" ] || _newest="-"

	if [ -f "$_f" ]; then
		_prevline=$(tail -n 1 "$_f" 2>/dev/null)
		_pe=$(printf '%s' "$_prevline" | awk -F'\t' '{print $1 + 0}')
		_pn=$(printf '%s' "$_prevline" | awk -F'\t' '{print $4}')
		_pnew=$(printf '%s' "$_prevline" | awk -F'\t' '{print $5}')
		if [ "$_newest" = "${_pnew:-}" ] && [ "$_n" = "${_pn:-}" ] &&
		   [ $(( _now - ${_pe:-0} )) -lt "${USAGE_SAMPLE_INTERVAL:-21600}" ]; then
			return 0
		fi
	fi

	_sp=$(loc_store_path "$_h" 2>/dev/null) || return 0
	[ -d "$_sp" ] || return 0
	_du=$(df -k "$_sp" 2>/dev/null | awk 'NR == 2 {printf "%s\t%s", $3 * 1024, $4 * 1024}')
	[ -n "$_du" ] || return 0
	need_dir "$(dirname "$_f")" || return 0
	printf '%s\t%s\t%s\t%s\n' "$_now" "$_du" "$_n" "$_newest" >>"$_f" 2>/dev/null || true
	dbg "usage sample for '$_h': $_du, $_n snapshots, newest $_newest"
	return 0
}

## The samples of a location from EVERY cache, oldest first: root's shared
## series and this user's own are the same measurement of the same disk, so a
## reader that sees only one of them contradicts the other -- the table said
## "966.7G??" from the shared series while the footer said "1.86T free" from a
## user's stale one.
usage_series() {                # <handle>
	for _us_d in $(cache_read_dirs); do
		[ -f "$_us_d/usage.$1.tsv" ] && cat "$_us_d/usage.$1.tsv"
	done | LC_ALL=C sort -t"$(printf '\t')" -k1,1n -u
	return 0
}

## Growth from the series, and how long the free space lasts at that rate.
## Emits: per-day-bytes <TAB> free <TAB> days-left <TAB> span-days <TAB> samples
## Nothing at all until the series is long enough to mean something.
## A change of capacity (used + free) of more than 10% starts a new series,
## so switching or replacing a volume does not report the switch as growth or
## thinning, while real-world df jitter on the same volume stays in one series.
usage_trend() {
	usage_series "$1" | awk -F'\t' -v minspan="${USAGE_MIN_SPAN:-7200}" '
		NF >= 3 {
			cap = $2 + $3
			if (n > 0) {
				diff = (cap > prev_cap) ? cap - prev_cap : prev_cap - cap
				mcap = (cap > prev_cap) ? cap : prev_cap
				if (prev_cap <= 0 || cap <= 0 || diff > mcap * 0.10) n = 0
			}
			if (n == 0) { e0 = $1; u0 = $2 }
			prev_cap = cap
			e1 = $1; u1 = $2; free = $3; n++
		}
		END {
			if (n < 2) exit 1;
			span = e1 - e0;
			if (span < minspan) exit 1;
			per = (u1 - u0) * 86400 / span;
			days = (per > 0) ? free / per : -1;
			printf "%d\t%d\t%d\t%.1f\t%d\n", per, free, days, span / 86400, n;
		}
	'
}

## the sweep never acts on a record alone: the live mount table must confirm a
## read-only Time Machine snapshot mount at exactly that path.
mount_table_is_snapshot() {
	mount_table | awk -v p="$1" -v q="$(mount_table_alt "$1")" '
		(index($0, " on " p " (") > 0 || index($0, " on " q " (") > 0) &&
		index($0, "com.apple.TimeMachine.") == 1 &&
		index($0, "read-only") > 0 { f = 1 }
		END { exit(f ? 0 : 1) }
	'
}

mounts_file() { printf '%s/mounts.cache\n' "$(cache_write_dir)"; }

## Snapshot mounts under MOUNT_ROOT that NO record knows about.
##
## The sweep reconciles records against reality -- a record with nothing behind
## it is dropped. This is the other direction, and it is the one that leaks: a
## run killed between mounting a snapshot and recording it, or one whose record
## went while the umount failed, leaves that snapshot mounted for ever. Nothing
## says it is there, so nothing ever releases it, and a mounted snapshot is
## exactly what blocks Time Machine's thinning. Seen on horse on 2026-09-16
## after an index run died: one snapshot pinned, mounts.cache empty.
##
## MOUNT_ROOT is my-tm's own directory, so a snapshot mounted under it that no
## record claims is my-tm's to release.
mounts_orphans() {
	_mo_k=$(mounts_read_all | awk -F'\t' 'NF { print $3 }')
	mount_table |
		awk -v root="$MOUNT_ROOT/" -v known="$_mo_k" '
		BEGIN { n = split(known, k, "\n"); for (i = 1; i <= n; i++) if (k[i] != "") seen[k[i]] = 1 }
		# only snapshot mounts my-tm made, never anything else on this Mac
		index($0, "com.apple.TimeMachine.") != 1 { next }
		!match($0, / on .* \(/) { next }
		{ mp = substr($0, RSTART + 4, RLENGTH - 6)
		  # /private/var/... and /var/... are the same place
		  bare = mp; sub(/^\/private/, "", bare)
		  if (index(mp, root) != 1 && index(bare, root) != 1) next
		  if (mp in seen || bare in seen) next
		  print mp }'
	return 0
}

mounts_read_all() {
	for _d in $(cache_read_dirs); do
		[ -f "$_d/mounts.cache" ] || continue
		cat "$_d/mounts.cache" 2>/dev/null
	done
	return 0
}

## ID  loc  mountpoint  made-at  ttl-seconds  pid  flags
mount_record_add() {
	_f=$(mounts_file)
	_old=""
	[ -f "$_f" ] && _old=$(awk -F'\t' -v m="$3" '$3 != m' "$_f" 2>/dev/null)
	{
		[ -n "$_old" ] && printf '%s\n' "$_old"
		printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$(now_epoch)" "$4" "$$" "$5"
	} | atomic_write "$_f" 2>/dev/null || dbg "mount record not writable: $_f"
	return 0
}

mount_record_drop() {
	for _d in $(cache_read_dirs); do
		_f="$_d/mounts.cache"
		[ -f "$_f" ] || continue
		[ -w "$_f" ] || continue
		awk -F'\t' -v m="$1" '$3 != m' "$_f" 2>/dev/null | atomic_write "$_f" 2>/dev/null
	done
	return 0
}

## snap_mount <loc> <ts> <ttl-seconds> <flags> [<mountpoint>]
## echoes the mountpoint it used.  Idempotent: an already-mounted snapshot is
## reused and its record refreshed.
snap_mount() {
	_loc="$1"; _ts="$2"; _ttl="$3"; _flags="$4"; _mp="${5:-}"
	[ -n "$_mp" ] || _mp=$(mnt_point_for "$_loc" "$_ts")
	_vol_src=$(loc_volume "$_loc")
	_apfs=$(snap_apfs_name "$_loc" "$_ts")
	_id=$(snap_id "$(loc_uuid "$_loc")" "$_ts")

	## A local snapshot IS the volume root, so it must be mounted at the path
	## that root is expected at -- mounting one level up would put every file
	## one directory away from where every reader looks for it.
	if [ -z "${5:-}" ] && [ "$(loc_target "$_loc")" = "local" ]; then
		_mp=$(snap_volume_root_at "$_mp" "$_loc" "$_ts" "Data")
	fi

	if mount_table_has "$_mp"; then
		dbg "already mounted: $_mp"
		mount_record_add "$_id" "$_loc" "$_mp" "$_ttl" "$_flags"
		printf '%s\n' "$_mp"
		return 0
	fi

	## Already mounted elsewhere -- macOS mounts local snapshots under
	## /Volumes/com.apple.TimeMachine.localsnapshots/ for its own purposes, and
	## a second mount_apfs of the same snapshot fails with "Resource busy".
	## Use what is there, and never record it as ours: unmounting a mount we
	## did not make is not our business.
	_foreign=$(mount_table_find_snapshot "$_apfs")
	if [ -n "$_foreign" ]; then
		dbg "$_apfs is already mounted by the system at $_foreign -- reusing it"
		printf '%s\n' "$_foreign"
		return 0
	fi
	need_dir "$_mp" || { warn "cannot create mountpoint: $_mp"; return 1; }
	## echo the command, then silence only ITS output: "run_traced cmd >/dev/null 2>&1"
	## swallows the echo too, which made -V hide the very calls it exists to show
	run_echo mount_apfs -o nobrowse -s "$_apfs" "$_vol_src" "$_mp"
	## its error is KEPT for the warning below: without it a failure cannot
	## say whether the disk went away, was busy, or refused the snapshot
	if _sm_err=$(mount_apfs -o nobrowse -s "$_apfs" "$_vol_src" "$_mp" 2>&1 >/dev/null); then
		why "read-only snapshot mount, nobrowse so it does not land on the desktop; no root needed, and it pins the snapshot until released"
		mount_record_add "$_id" "$_loc" "$_mp" "$_ttl" "$_flags"
		printf '%s\n' "$_mp"
		return 0
	fi
	## Is the LOCATION the problem rather than this snapshot? Two causes, one
	## verdict: macOS refusing the volume, and the volume no longer being
	## there. Each gives the same answer for every remaining snapshot, so each
	## is named once and 3 tells the caller to stop instead of hearing it 57
	## times. Anything else below belongs to this snapshot alone.
	case "$_sm_err" in
		## What is KNOWN is the refusal: every snapshot here will answer the
		## same, which is why this returns 3 and the walk stops. What is NOT
		## known is which grant macOS withheld -- Full Disk Access is the
		## usual one, and an external disk has its own Removable Volumes
		## class -- so the line names the refusal and the likely causes
		## rather than asserting one. It said "Full Disk Access is missing"
		## until 2026-11-05, which is a diagnosis in the voice of a finding.
		*"Operation not permitted"*)
			warn "$_loc: macOS refused the snapshot mount (Operation not permitted) -- every snapshot here will answer the same. Usually Full Disk Access, which the jobs hold through their launcher ($US --install builds it, my-fda list shows it); on an external disk it can be Removable Volumes instead."
			return 3 ;;
	esac
	if ! loc_reachable "$_loc"; then
		warn "$_loc: gone -- the disk is no longer attached, so no snapshot of it can be mounted"
		return 3
	fi
	if ! snap_names "$_loc" 2>/dev/null | grep -qx "$_ts"; then
		## Time Machine adds and thins constantly, and local snapshots are
		## purgeable at any age: a list read a minute ago can already be wrong
		warn "$(ts_display "$_ts"): gone from '$_loc' since the list was read ($US refresh $_loc)"
		## 4, not 1: nothing failed to mount -- the snapshot is not there any
		## more. The two are opposite verdicts for whoever counts them. One is
		## Time Machine working as designed, the other is something to fix.
		rmdir "$_mp" 2>/dev/null
		return 4
	fi
	warn "mount failed: $_apfs on $_vol_src${_sm_err:+: $(printf '%s' "$_sm_err" | tr '\n' ' ')}"
	rmdir "$_mp" 2>/dev/null
	return 1
}

snap_umount() {
	_mp="$1"; _force="${2:-0}"
	if ! mount_table_has "$_mp"; then
		mount_record_drop "$_mp"
		rmdir "$_mp" 2>/dev/null
		return 0
	fi
	if [ "$_force" = "1" ]; then
		run_echo umount -f "$_mp"
		umount -f "$_mp" >/dev/null 2>&1 || return 1
	else
		run_echo umount "$_mp"
		umount "$_mp" >/dev/null 2>&1 || return 1
	fi
	mount_record_drop "$_mp"
	rmdir "$_mp" 2>/dev/null
	return 0
}

#############################################################################
## TRANSIENT MOUNTS -- made on the way into a command, released on the way out
#############################################################################

cleanup_transient() {
	_rc=$?
	[ -f "${TRANSIENT_LIST:-}" ] || return $_rc
	while IFS= read -r _m; do
		[ -n "$_m" ] || continue
		snap_umount "$_m" 0 >/dev/null 2>&1
	done <"$TRANSIENT_LIST"
	rm -f "$TRANSIENT_LIST"
	return $_rc
}

## the private run directory goes last, after everything listed in it is undone
cleanup_run_dir() {
	[ "$(exec sh -c 'echo $PPID')" = "${RUN_DIR_OWNER:-}" ] || return 0
	case "${RUN_DIR:-}" in
		*/my-tm.run.*) rm -rf "$RUN_DIR" ;;
	esac
	return 0
}

## hdiutil keeps attaching after the run that started it is gone -- an ssh
## session that drops, a Ctrl-C, a killed daemon -- so every interrupted run
## left one behind, and they pile up and compete for the same image: six of
## them were found on one store, none finished. TERM alone does not stop
## hdiutil; KILL does.
cleanup_attach() {
	if [ -f "${ATTACH_PIDFILE:-}" ]; then
		_cat_p=$(cat "$ATTACH_PIDFILE" 2>/dev/null)
		rm -f "$ATTACH_PIDFILE"
		if [ -n "$_cat_p" ] && kill -0 "$_cat_p" 2>/dev/null; then
			kill "$_cat_p" 2>/dev/null
			sleep 1
			kill -0 "$_cat_p" 2>/dev/null && kill -9 "$_cat_p" 2>/dev/null
			dbg "stopped the attach still running as pid $_cat_p"
		fi
	fi
	## Then the lock -- after the attach is stopped, never before, or a second
	## run would start attaching the image while ours is still going. Only a
	## lock whose owner is THIS run: a record that points at someone else's
	## lock is released by them, not by us.
	if [ -f "${ATTACH_LOCKFILE:-}" ]; then
		_cat_l=$(cat "$ATTACH_LOCKFILE" 2>/dev/null)
		rm -f "$ATTACH_LOCKFILE"
		if [ -n "$_cat_l" ] && [ "$(cat "$_cat_l/owner" 2>/dev/null)" = "$$" ]; then
			attach_unlock "$_cat_l"
			dbg "released the attach lock $_cat_l"
		fi
	fi
	return 0
}

cleanup_all() {
	_ca_rc=$?
	cleanup_attach; cleanup_transient; cleanup_images; cleanup_volumes; cleanup_run_dir
	return $_ca_rc
}
trap 'cleanup_all' EXIT
trap 'cleanup_all; exit 130' INT
trap 'cleanup_all; exit 143' TERM
## HUP is how a dropped ssh session ends a remote run -- without it the run
## died with its attach still going.
trap 'cleanup_all; exit 129' HUP

## ...and ONLY NOW the private run directory, because a resource made before
## its handler is armed is a resource an interrupt leaks: RUN_DIR used to be
## created at the top of the file and the traps installed ~2900 lines later,
## so a signal arriving in between killed the shell with the directory already
## on disk and nothing to remove it. The owner comes first for the same
## reason -- cleanup_run_dir removes nothing when RUN_DIR_OWNER is unset.
## The process that made RUN_DIR, and the only one allowed to remove it. $$ is
## the same in every subshell, so it cannot tell them apart: a subshell that
## sets its own EXIT trap -- cmd_backup does -- would delete the directory out
## from under the run that is still using it. This yields the pid of the shell
## actually running, subshell or not.
RUN_DIR_OWNER=$(exec sh -c 'echo $PPID')
RUN_DIR=$(mktemp -d "$RUN_TMPDIR/my-tm.run.XXXXXX" 2>/dev/null) || {
	printf ' !!! cannot create a private directory for this run under %s\n' "$RUN_TMPDIR" >&2
	exit 1
}
TRANSIENT_LIST="$RUN_DIR/transient"
## Volumes WE mounted, to be put back exactly as they were. A file for the
## same reason as above: every caller reaches this through a subshell.
TRANSIENT_VOLUMES="$RUN_DIR/volumes"
## Disk images WE attached, to be detached again on the way out.
TRANSIENT_IMAGES="$RUN_DIR/images"
## The attach running right now, if any. A file, because image_attach is
## called inside $(...) and the pid would die with that subshell.
ATTACH_PIDFILE="$RUN_DIR/attach.pid"
## ...and the attach lock this run holds, so an interrupted run hands it back
## instead of leaving the next one to wait for a dead owner and then break it
ATTACH_LOCKFILE="$RUN_DIR/attach.lock"

## transient_snapshot <loc> <ts> -- echo the mountpoint, release it at exit.
## Safe to call from inside $(...): the list it appends to is a file.
transient_snapshot() {
	_mp=$(snap_mount "$1" "$2" "$TRANSIENT_TTL" "transient") || return 1
	if [ ! -f "$TRANSIENT_LIST" ] || ! grep -qxF "$_mp" "$TRANSIENT_LIST" 2>/dev/null; then
		printf '%s\n' "$_mp" >>"$TRANSIENT_LIST"
	fi
	printf '%s\n' "$_mp"
	return 0
}

#############################################################################
## THE SWEEP  (maintenance job, and after every mount)
#############################################################################

## Which of the mountpoints on stdin have open files -- ONE lsof for all of
## them.  lsof costs seconds per call, so asking it once per mount turns
## releasing a few dozen into minutes.
busy_mounts() {
	_bl=$(tmp_file busy) || return 0
	cat >"$_bl"
	if [ ! -s "$_bl" ]; then
		rm -f "$_bl"
		return 0
	fi
	_bo=$(tmp_file busyout) || { rm -f "$_bl"; return 0; }
	_bd="$_bo.done"

	## lsof enumerates EVERY mount on the machine, so one unresponsive
	## filesystem anywhere wedges it -- in an uninterruptible wait, where no
	## signal reaches it, not even KILL. Observed on a live machine: every
	## lsof call blocked for ever, including `lsof /tmp`. A daemon that runs
	## every MAINT_INTERVAL seconds must not be able to stop for good because
	## of that, so the wait is bounded.
	## The sentinel file, not `kill -0`, says it finished: an exited child
	## the shell has not reaped yet still answers kill -0, which would read
	## as a timeout.
	{ tr '\n' '\0' <"$_bl" | xargs -0 lsof -n -P -- 2>/dev/null >"$_bo"; : >"$_bd"; } &
	_bp=$!
	_bi=0
	while [ ! -f "$_bd" ]; do
		[ "$_bi" -ge "$LSOF_TIMEOUT" ] && break
		sleep 1
		_bi=$(( _bi + 1 ))
	done

	if [ ! -f "$_bd" ]; then
		kill "$_bp" 2>/dev/null
		warn "lsof did not answer in ${LSOF_TIMEOUT}s -- every candidate mount is treated as BUSY"
		why "so nothing is released on a guess; the stuck lsof cannot be killed and is left behind"
		cat "$_bl"
		rm -f "$_bl" "$_bo" "$_bd"
		return 0
	fi
	awk 'NR > 1 {print $NF}' "$_bo" | sort -u
	rm -f "$_bl" "$_bo" "$_bd"
	return 0
}

tm_backup_running() {
	tmutil status 2>/dev/null | grep -q 'Running = 1'
}

## Live Time Machine backup status from `tmutil status`, formatted for `status`
## (one summary line, plus a second line explaining APFS projected totalBytes
## when a run looks like a full-volume re-copy despite a prior backup or while
## Percent is well ahead of bytes/totalBytes). Returns 1 when no backup runs.
## Arg 1: "1" when a non-local location already holds a completed backup (table
## or usage log), else "0". Arg 2: Data volume used bytes (empty asks df).
tm_running_status() {           # [<has_prior_backup> [<data_used_bytes>]]
	_trs_prior="${1:-0}"
	_trs_data="${2:-}"
	_trs_raw=$(tmutil status 2>/dev/null) || return 1
	_trs_parsed=$(printf '%s\n' "$_trs_raw" | LC_ALL=C awk '
		function val(s) {
			sub(/^[^=]*=[[:space:]]*/, "", s)
			sub(/;[[:space:]]*$/, "", s)
			gsub(/^"|"$/, "", s)
			return s
		}
		function f(v) { return (v == "" ? "-" : v) }
		/^[[:space:]]*Running[[:space:]]*=/               { run = val($0) }
		/^[[:space:]]*BackupPhase[[:space:]]*=/           { phase = val($0) }
		/^[[:space:]]*DestinationMountPoint[[:space:]]*=/ { dest = val($0) }
		/^[[:space:]]*Percent[[:space:]]*=/               { pct = val($0) }
		/^[[:space:]]*TimeRemaining[[:space:]]*=/         { rem = val($0) }
		/^[[:space:]]*bytes[[:space:]]*=/                 { bytes = val($0) }
		/^[[:space:]]*totalBytes[[:space:]]*=/            { tbytes = val($0) }
		/^[[:space:]]*files[[:space:]]*=/                 { files = val($0) }
		/^[[:space:]]*totalFiles[[:space:]]*=/            { tfiles = val($0) }
		END {
			if (run != "1") exit 1
			printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", f(phase), f(dest), f(pct), f(rem), f(bytes), f(tbytes), f(files), f(tfiles)
		}
	') || return 1
	IFS="$(printf '\t')" read -r _trs_phase _trs_dest _trs_pct _trs_rem _trs_bytes _trs_tbytes _trs_files _trs_tfiles <<_TRSEOF
$_trs_parsed
_TRSEOF
	[ "$_trs_phase" = "-" ] && _trs_phase=""
	[ "$_trs_dest" = "-" ] && _trs_dest=""
	[ "$_trs_pct" = "-" ] && _trs_pct=""
	[ "$_trs_rem" = "-" ] && _trs_rem=""
	[ "$_trs_bytes" = "-" ] && _trs_bytes=""
	[ "$_trs_tbytes" = "-" ] && _trs_tbytes=""
	[ "$_trs_files" = "-" ] && _trs_files=""
	[ "$_trs_tfiles" = "-" ] && _trs_tfiles=""

	_trs_line="Time Machine: ${_trs_phase:-Running}"
	_trs_pct_int=""
	if [ -n "$_trs_pct" ]; then
		_trs_pct_disp=$(LC_ALL=C awk -v p="$_trs_pct" 'BEGIN{
			v = p + 0
			if (v <= 0) exit
			if (v < 0.01) printf "<1%%"
			else printf "%d%%", int(v * 100 + 0.5)
		}')
		_trs_pct_int=$(LC_ALL=C awk -v p="$_trs_pct" 'BEGIN{
			v = p + 0
			if (v > 0) printf "%d", int(v * 100 + 0.5)
		}')
		[ -n "$_trs_pct_disp" ] && _trs_line="$_trs_line $_trs_pct_disp"
	fi
	[ -n "$_trs_dest" ] && _trs_line="$_trs_line to $_trs_dest"
	_trs_detail=""
	_trs_bh=""; _trs_th=""
	if [ -n "$_trs_tbytes" ] && LC_ALL=C awk -v t="$_trs_tbytes" 'BEGIN{exit !(t + 0 > 0)}'; then
		_trs_bh=$(human_bytes "${_trs_bytes:-0}")
		_trs_th=$(human_bytes "$_trs_tbytes")
		if [ -n "$_trs_tfiles" ] && LC_ALL=C awk -v f="$_trs_tfiles" 'BEGIN{exit !(f + 0 > 0)}'; then
			_trs_detail="$_trs_bh copied (${_trs_files:-0} files) of $_trs_th projected ($_trs_tfiles items)"
		else
			_trs_detail="$_trs_bh copied of $_trs_th projected"
		fi
	fi
	if [ -n "$_trs_rem" ] && LC_ALL=C awk -v r="$_trs_rem" 'BEGIN{exit !(r + 0 > 0)}'; then
		_trs_rem_s=$(LC_ALL=C awk -v r="$_trs_rem" 'BEGIN{printf "%d", int(r + 0.5)}')
		_trs_detail="${_trs_detail:+$_trs_detail, }~$(human_age "$_trs_rem_s") left"
	fi
	[ -n "$_trs_detail" ] && _trs_line="$_trs_line -- $_trs_detail"
	printf '%s\n' "$_trs_line"

	## APFS Time Machine reports the whole volume's projected size as totalBytes
	## even on incremental backups (unchanged items are propagated inside the
	## backup store, not re-copied). Explain it when Percent already proves
	## propagation (ahead of bytes/totalBytes by >=15 points) or when an early
	## run's totalBytes matches >=75% of the Data volume despite a prior backup.
	if [ -n "$_trs_th" ]; then
		_trs_cpct=$(LC_ALL=C awk -v b="${_trs_bytes:-0}" -v t="$_trs_tbytes" 'BEGIN{printf "%d", int((b + 0) * 100 / (t + 0))}')
		if [ -n "$_trs_pct_int" ] && [ "$_trs_pct_int" -ge $(( _trs_cpct + 15 )) ]; then
			printf 'Time Machine: totalBytes (%s) is the APFS volume'"'"'s projected size, not bytes to copy -- unchanged files are propagated (%s%% done with %s copied)\n' \
				"$_trs_th" "$_trs_pct_int" "$_trs_bh"
		elif [ "$_trs_prior" = "1" ]; then
			if [ -z "$_trs_data" ]; then
				_trs_data=$(df -k /System/Volumes/Data 2>/dev/null | awk 'NR == 2 {printf "%.0f\n", $3 * 1024}')
			fi
			if [ -n "$_trs_data" ] && LC_ALL=C awk -v t="$_trs_tbytes" -v d="$_trs_data" 'BEGIN{exit !(d + 0 > 0 && (t + 0) * 100 >= (d + 0) * 75)}'; then
				printf 'Time Machine: totalBytes (%s) matches the Data volume (~%s used) despite a prior backup -- APFS Time Machine reports the whole volume as totalBytes and propagates unchanged files once scanned, so early ETA runs high\n' \
					"$_trs_th" "$(human_bytes "$_trs_data")"
			fi
		fi
	fi
	return 0
}

## Does Time Machine back this Mac up on its own schedule? When it does, a
## finished run is a better trigger for indexing than any clock my-tm could keep.
tm_autobackup_on() {
	[ "$(defaults read /Library/Preferences/com.apple.TimeMachine AutoBackup 2>/dev/null)" = "1" ]
}

## free percent of a mounted volume
vol_free_pct() {
	df -k "$1" 2>/dev/null | awk 'NR == 2 { if ($2 > 0) printf "%d\n", ($4 * 100) / $2; else print 100 }'
}

## Should the sweep leave this mount alone? Only while the index run that
## made it is still ALIVE: kill -9 cannot be trapped, and a dead indexer
## would otherwise pin its snapshot against thinning for good.
indexer_still_running() {
	case "${1:-}" in
		*indexer*) : ;;
		*) return 1 ;;
	esac
	[ -n "${2:-}" ] || return 1
	## ps, not kill -0: the indexer runs as root, and kill -0 from any other
	## user answers "not permitted" -- which reads exactly like "not running"
	ps -p "$2" >/dev/null 2>&1
}

sweep() {
	_now=$(now_epoch)
	## first the mounts nothing remembers: they have no TTL to wait for and no
	## record to consult, so the only question is whether anything is using them
	for _so in $(mounts_orphans); do
		if printf '%s\n' "$_so" | busy_mounts | grep -qxF "$_so"; then
			dbg "sweep: unrecorded mount is in use, left alone ($_so)"
			continue
		fi
		msg "releasing a mount nothing recorded: $_so"
		why "a snapshot left mounted blocks Time Machine's thinning"
		snap_umount "$_so" || warn "could not release $_so"
	done
	_records=$(mounts_read_all)
	[ -n "$_records" ] || return 0
	_urgent=0
	tm_backup_running && _urgent=1

	_tmp=$(tmp_file sweep) || return 1
	printf '%s\n' "$_records" >"$_tmp"
	## one lsof for every recorded mountpoint, before touching any of them
	_busy=$(awk -F'\t' '{print $3}' "$_tmp" | busy_mounts)
	while IFS="$(printf '\t')" read -r _id _loc _mp _made _ttl _pid _flags; do
		[ -n "${_mp:-}" ] || continue
		## reconcile first: a record with nothing real behind it is dropped,
		## never obeyed.
		_isimage=0
		case "${_flags:-}" in *image*) _isimage=1 ;; esac
		if [ "$_isimage" = "1" ]; then
			## an attached image is an ordinary volume, not a snapshot mount
			if ! mount_table_has "$_mp"; then
				dbg "sweep: image record with nothing attached ($_mp)"
				mount_record_drop "$_mp"
				continue
			fi
		elif ! mount_table_is_snapshot "$_mp"; then
			dbg "sweep: stale record dropped ($_mp)"
			mount_record_drop "$_mp"
			continue
		fi
		if indexer_still_running "${_flags:-}" "${_pid:-}"; then
			dbg "sweep: indexer mount exempt, pid $_pid still running ($_mp)"
			continue
		fi
		case "${_flags:-}" in
			*indexer*)
				dbg "sweep: indexer pid ${_pid:-?} is gone -- its mount is no longer exempt ($_mp)"
				_expired_indexer=1
				;;
		esac
		_age=$(( _now - ${_made:-0} ))
		_expired=0
		[ "$_age" -ge "${_ttl:-0}" ] && _expired=1
		[ "${_expired_indexer:-0}" = "1" ] && _expired=1
		_expired_indexer=0
		if [ "$_urgent" = "1" ]; then
			_expired=1
			dbg "sweep: a backup is running -- TTL overridden for $_mp"
		else
			_t=$(loc_target "${_loc:-}" 2>/dev/null || true)
			if [ -n "${_t:-}" ] && [ -d "$_t" ]; then
				_free=$(vol_free_pct "$_t")
				if [ -n "$_free" ] && [ "$_free" -lt "$HEALTH_MIN_FREE_PCT" ]; then
					_expired=1
					dbg "sweep: $_loc below ${HEALTH_MIN_FREE_PCT}% free -- releasing $_mp"
				fi
			fi
		fi
		[ "$_expired" = "1" ] || continue
		if printf '%s\n' "$_busy" | grep -qxF "$_mp" 2>/dev/null; then
			dbg "sweep: $_mp still has open files -- retrying next round"
			continue
		fi
		if [ "$_isimage" = "1" ]; then
			msg "detaching image after its grace period: $_mp"
			if image_detach "$_mp"; then
				mount_record_drop "$_mp"
			else
				warn "could not detach $_mp (retrying next round)"
			fi
			continue
		fi
		msg "releasing expired mount: $_mp"
		snap_umount "$_mp" 0 >/dev/null 2>&1 ||
			warn "could not release $_mp (retrying next round)"
	done <"$_tmp"
	rm -f "$_tmp"
	return 0
}

#############################################################################
## THE /tm TREE
##   <loc>/<ts>/<vol>   symlink into the private mount area (dangling until
##                      that snapshot is mounted -- `ls` still shows what exists)
##   <loc>/latest       symlink to the newest <ts>
##   <loc>/by-id/<ts>_<ID>
##   <loc>/REMOTE       text file for an ssh location
#############################################################################

tm_root() {
	if [ -d "$FIRMLINK" ]; then printf '%s\n' "$FIRMLINK"; else printf '%s\n' "$MOUNT_ROOT"; fi
}

tm_refresh_loc() {
	_h="$1"
	_base="$MOUNT_ROOT/$_h"
	need_dir "$_base" || return 1

	if loc_is_remote "$_h"; then
		_t=$(loc_target "$_h")
		_idir=$(loc_install_dir "$_h")
		{
			printf 'This location lives on another machine:  %s\n' "$_t"
			printf 'Its snapshots cannot be browsed from here (that would need sshfs/macFUSE).\n\n'
			printf '  %s ls %s              list its snapshots from here (over ssh)\n' "$US" "$_h"
			printf '  %s cat|cp|open <ID> <PATH>   fetch one file from it (over ssh)\n' "$US"
			printf '  ssh %s              log in, then browse %s/%s/ there\n\n' \
				"$(remote_host "$_t")" "$FIRMLINK" "$_h"
			if [ -n "$_idir" ]; then
				printf 'my-tm installed there: yes, %s\n' "$_idir"
			else
				printf 'my-tm installed there: no -- run: %s --install %s\n' "$US" "$(remote_host "$_t")"
			fi
		} | atomic_write "$_base/REMOTE"
		return 0
	fi

	_rows=$(snapshots_get "$_h")
	[ -n "$_rows" ] || return 0

	## what should exist
	_want=$(tmp_file tree) || return 1
	printf '%s\n' "$_rows" | awk -F'\t' '{print $2}' | sort >"$_want"

	## drop stale snapshot dirs (never touch anything we did not make)
	for _d in "$_base"/*; do
		[ -e "$_d" ] || continue
		_n=$(basename "$_d")
		case "$_n" in
			latest|by-id|REMOTE) continue ;;
		esac
		case "$_n" in
			[0-9][0-9][0-9][0-9]-*) : ;;
			*) continue ;;
		esac
		if ! grep -qx "$_n" "$_want" 2>/dev/null; then
			mount_table_has "$_d" && continue
			rm -rf "$_d" 2>/dev/null
		fi
	done
	rm -f "$_want"

	need_dir "$_base/by-id" || return 1
	_newest=""
	while IFS="$(printf '\t')" read -r _l _ts _ep _id _xid _f _a _t2 _u _st _vol; do
		[ -n "${_ts:-}" ] || continue
		[ "${_vol:-}" = "-" ] && _vol="Data"
		[ -n "${_vol:-}" ] || _vol="Data"
		need_dir "$_base/$_ts" || continue
		_target=$(mnt_volume_path_expected "$_l" "$_ts" "$_vol")
		if [ ! -L "$_base/$_ts/$_vol" ]; then
			rm -rf "${_base:?}/${_ts:?}/${_vol:?}" 2>/dev/null
			ln -s "$_target" "$_base/$_ts/$_vol" 2>/dev/null
		fi
		ln -sfn "../$_ts" "$_base/by-id/${_ts}_${_id}" 2>/dev/null
		_newest="$_ts"
	done <<_EOF
$(printf '%s\n' "$_rows" | sort -t"$(printf '\t')" -k3,3n)
_EOF
	[ -n "$_newest" ] && ln -sfn "$_newest" "$_base/latest" 2>/dev/null
	return 0
}

tm_refresh() {
	need_dir "$MOUNT_ROOT" || err "cannot create $MOUNT_ROOT"
	_locs="${1:-}"
	[ -n "$_locs" ] || _locs=$(locations_all | awk -F'\t' '{print $1}')
	while IFS= read -r _h; do
		[ -n "$_h" ] || continue
		loc_ready "$_h" || continue
		dbg "refreshing tree for $_h"
		tm_refresh_loc "$_h"
	done <<_EOF
$_locs
_EOF
	return 0
}

tm_write_readme() {
	[ -d "$MOUNT_ROOT" ] || return 0
	## Name the firmlink, the path the user types -- not tm_root, which is
	## $MOUNT_ROOT until the reboot that creates $FIRMLINK. --install runs
	## BEFORE that reboot, so the text would otherwise be stale the moment it
	## is reachable, and only refresh could correct it. Written this way it
	## is right once, and --install is its only writer.
	_r="$FIRMLINK"
	cat <<_EOF | atomic_write "$MOUNT_ROOT/README" 2>/dev/null
Time Machine snapshots, browsable as ordinary directories.

  $_r/<location>/<snapshot>/<volume>/...   one backup, as it was
  $_r/<location>/latest/                   the newest one
  $_r/<location>/by-id/<ts>_<ID>           reach one by the ID my-tm prints

A snapshot directory is EMPTY until that snapshot is mounted -- the listing
tells you which backups exist, my-tm fills one in when you ask for it:

  my-tm mount <ID> 20m      mount it for twenty minutes
  my-tm ls <location>       what is in there
  my-tm <path>                every version of a file, and where

A mounted snapshot cannot be deleted, so Time Machine's thinning stops against
it -- that is why every mount carries a lifetime and is released again.
_EOF
	return 0
}

#############################################################################
## THE VERSION STORE
##   Snapshots are immutable, so a (path, snapshot) stat is a permanent fact:
##   never invalidated, only ever added to.  lookup answers from here without
##   mounting, and files in what it had to read live.
##     loc <TAB> ts <TAB> path <TAB> inode <TAB> size <TAB> mtime
##   inode "-" means: verified absent from that snapshot.
#############################################################################

## The version store proper, kept in TIME order whatever order the walks came in.
##
##   <loc>.versions/base.<XX>.gz      the earliest indexed snapshot, in 256 buckets
##   <loc>.versions/base.ts           which snapshot that is
##   <loc>.versions/d.<ts>.tsv.gz     what changed since the indexed snapshot before it
##   <loc>.versions/.prev.<ts>.gz     the newest one whole, so the next backup's
##                                    delta needs nothing reconstructed
##
## A full snapshot is ~4.4M rows of path+size+mtime: 722 MB raw, 35 MB gzipped
## (measured). Keeping one per snapshot would be gigabytes, so only the first is
## stored whole and the rest as deltas -- at the measured 0.4 % churn that is a
## couple of hundred KB each. The baseline is bucketed by a hash of the path so
## a single-path query decompresses ~140 KB instead of 35 MB.
##
## Each delta is taken against its neighbour IN TIME, never against the walk
## before it: index --all fills in older snapshots after newer ones are
## indexed, and a lookup replays the deltas by name. A snapshot walked out of
## order therefore rewrites the delta of the one after it (or becomes the new
## baseline), in a hard-linked copy of the store that is swapped in whole.
vs_dir() { printf '%s/%s.versions\n' "$(index_dir)" "$1"; }

## Which baseline bucket a path lives in. Must match vs_write_baseline exactly:
## the last two characters of the path, with anything awkward folded to "_".
vs_bucket() {
	_p="$1"
	case "$_p" in
		?) _l="$_p" ;;
		*) _l=${_p#"${_p%??}"} ;;
	esac
	printf '%s' "$_l" | sed 's/[^0-9a-zA-Z]/_/g'
	printf '\n'
}

## The delta files of a store in time order. A store written before the deltas
## were compressed holds d.<ts>.tsv; gzip -cdf reads both alike.
vs_delta_files() {
	for _df_f in "$1"/d.*.tsv.gz "$1"/d.*.tsv; do
		[ -f "$_df_f" ] || continue
		case "$_df_f" in *.tsv) [ -f "$_df_f.gz" ] && continue ;; esac
		printf '%s\n' "$_df_f"
	done | LC_ALL=C sort
}
vs_delta_ts() { vs_delta_files "$1" | sed 's|.*/d\.||; s|\.gz$||; s|\.tsv$||'; }
vs_delta_file() {
	if [ -f "$1/d.$2.tsv.gz" ]; then printf '%s\n' "$1/d.$2.tsv.gz"
	else printf '%s\n' "$1/d.$2.tsv"; fi
}
## every snapshot the store holds, baseline included, in time order
vs_chain_ts() { { cat "$1/base.ts" 2>/dev/null; vs_delta_ts "$1"; } | awk 'length > 0' | LC_ALL=C sort -u; }

## Every version of PATH the index knows about, with no mount at all.
## Emits: ts <TAB> size <TAB> mtime   ("-" for a snapshot that lacks the file)
vs_versions_for() {
	_loc="$1"; _p="$2"
	_d=$(vs_dir "$_loc")
	[ -f "$_d/base.ts" ] || return 1
	_bts=$(cat "$_d/base.ts" 2>/dev/null)
	[ -n "$_bts" ] || return 1
	_b=$(vs_bucket "$_p")
	_cur=$(gzip -cd "$_d/base.$_b.gz" 2>/dev/null |
		awk -F'\t' -v p="$_p" '$1 == p {printf "%s\t%s", $2, $3; exit}')
	[ -n "$_cur" ] || _cur=$(printf -- '-\t-')
	printf '%s\t%s\n' "$_bts" "$_cur"
	## then replay the deltas in time order, carrying the last known state; if
	## a delta somehow holds both, the file being THERE is the truth.
	## grep -F picks the few rows that mention the path out of millions and awk
	## only checks those: awk reading every row itself took 9s of 9.3 for one
	## lookup on horse (13 deltas, 4.6M rows), grep -F takes 0.25s.
	while IFS= read -r _vf_f; do
		[ -n "$_vf_f" ] || continue
		_vf_ts=${_vf_f##*/d.}; _vf_ts=${_vf_ts%.gz}; _vf_ts=${_vf_ts%.tsv}
		_vf_hit=$(gzip -cdf <"$_vf_f" 2>/dev/null | LC_ALL=C grep -F -- "$_p" |
			LC_ALL=C awk -F'\t' -v p="$_p" '
				$1 != p { next }
				$2 != "-" { print $2 "\t" $3; f = 1; exit }
				{ k = $2 "\t" $3 }
				END { if (!f && k != "") print k }')
		[ -n "$_vf_hit" ] && _cur=$_vf_hit
		printf '%s\t%s\n' "$_vf_ts" "$_cur"
	done <<_EOF
$(vs_delta_files "$_d")
_EOF
	return 0
}

## rows tagged with how late in the chain they come, for vs_fold
vs_ranked() { LC_ALL=C awk -v r="$1" 'length > 0 {print r "\t" $0}'; }

## Ranked rows in, one whole snapshot out, sorted like a walk's stats: per path
## the latest row wins, a real row beats an absent one of the same rank, and
## what ends up absent is left out.
vs_fold() {
	LC_ALL=C awk -F'\t' -v OFS='\t' '{print $2, $1 * 2 + ($3 != "-"), $3, $4}' |
	LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k2,2nr |
	LC_ALL=C awk -F'\t' -v OFS='\t' '$1 != last {last = $1; if ($3 != "-") print $1, $3, $4}' |
	LC_ALL=C sort
}

## the whole of snapshot TS, rebuilt from the baseline and the deltas up to it
vs_state() {                    # <dir> <ts> <out>
	{
		for _vs_b in "$1"/base.*.gz; do
			[ -f "$_vs_b" ] || continue
			gzip -cd "$_vs_b" 2>/dev/null
		done | vs_ranked 0
		_vs_r=0
		for _vs_t in $(vs_delta_ts "$1" | LC_ALL=C awk -v t="$2" '$0 <= t'); do
			_vs_r=$(( _vs_r + 1 ))
			gzip -cdf <"$(vs_delta_file "$1" "$_vs_t")" 2>/dev/null | vs_ranked "$_vs_r"
		done
	} | vs_fold >"$3"
}

## what changed from snapshot OLD to snapshot NEW, both whole and sorted.
## Removals are a difference of PATHS, never of whole lines. Comparing lines
## calls every CHANGED file removed as well -- its old line is gone -- so each
## delta carried both "here it is" and "it is gone" for the same path, and an
## absent row sorts before a real one (ASCII 45 before 48), so the phantom won
## every lookup. That is a backup reported as not holding a file it plainly holds.
vs_diff() {                     # <old> <new>
	_vf_o=$(tmp_file op) || return 1
	_vf_n=$(tmp_file np) || { rm -f "$_vf_o"; return 1; }
	LC_ALL=C cut -f1 "$1" | LC_ALL=C sort -u >"$_vf_o"
	LC_ALL=C cut -f1 "$2" | LC_ALL=C sort -u >"$_vf_n"
	{
		LC_ALL=C comm -13 "$1" "$2" || true
		LC_ALL=C comm -23 "$_vf_o" "$_vf_n" | LC_ALL=C awk 'length > 0 {printf "%s\t-\t-\n", $0}'
	} | LC_ALL=C sort -u
	rm -f "$_vf_o" "$_vf_n"
}

## Rows on stdin become d.<ts>.tsv.gz, written aside and renamed into place, so
## a reader never sees half a delta. A new file, never an overwrite: in a
## hard-linked copy of the store that is what keeps the original intact.
vs_put_delta() {                # <dir> <ts>
	if gzip -c >"$1/.d.$2.tmp" && mv -f "$1/.d.$2.tmp" "$1/d.$2.tsv.gz"; then
		rm -f "$1/d.$2.tsv"
		return 0
	fi
	rm -f "$1/.d.$2.tmp"
	return 1
}

## keep the newest snapshot whole, named for which one it is
vs_put_prev() {                 # <dir> <ts> <stats>
	gzip -c <"$3" >"$1/.prev.tmp" 2>/dev/null || { rm -f "$1/.prev.tmp"; return 1; }
	for _pp_f in "$1"/.prev.gz "$1"/.prev.*.gz; do
		[ -f "$_pp_f" ] && rm -f "$_pp_f"
	done
	mv -f "$1/.prev.tmp" "$1/.prev.$2.gz"
}

## Swap a rewritten copy in for the store. Two renames: if the run dies between
## them, vs_recover puts the untouched original back.
vs_swap() {                     # <dir> <copy>
	mv "$1" "$1.old.$$" 2>/dev/null || { rm -rf "$2"; return 1; }
	mv "$2" "$1" 2>/dev/null || { mv "$1.old.$$" "$1"; return 1; }
	rm -rf "$1.old.$$"
	return 0
}

## what a run that died mid-rewrite left behind, if its process is gone
vs_recover() {                  # <dir>
	for _rc_x in "$1".old.* "$1".new.*; do
		[ -d "$_rc_x" ] || continue
		ps -p "${_rc_x##*.}" >/dev/null 2>&1 && continue
		case "$_rc_x" in
			"$1".old.*)
				if [ ! -d "$1" ]; then
					mv "$_rc_x" "$1" && dbg "version store: put back $1 after an interrupted rewrite"
					continue
				fi ;;
		esac
		rm -rf "$_rc_x"
	done
	return 0
}

## Add one walked snapshot to the store in DIR.
vs_record_into() {              # <dir> <ts> <stats>
	_ri_d="$1"; _ri_t="$2"; _ri_s="$3"
	if [ ! -f "$_ri_d/base.ts" ]; then
		dbg "version store: writing the baseline from $_ri_t"
		vs_write_baseline "$_ri_d" "$_ri_s" || return 1
		printf '%s\n' "$_ri_t" >"$_ri_d/base.ts"
		vs_put_prev "$_ri_d" "$_ri_t" "$_ri_s"
		return 0
	fi
	_ri_chain=$(vs_chain_ts "$_ri_d")
	if printf '%s\n' "$_ri_chain" | grep -qxF -- "$_ri_t"; then
		dbg "version store: $_ri_t is recorded already"
		return 0
	fi
	_ri_p=$(printf '%s\n' "$_ri_chain" | LC_ALL=C awk -v t="$_ri_t" '$0 < t {p = $0} END {print p}')
	_ri_n=$(printf '%s\n' "$_ri_chain" | LC_ALL=C awk -v t="$_ri_t" '$0 > t {print; exit}')
	_ri_w=$(tmp_dir vs) || return 1

	if [ -z "$_ri_n" ]; then
		## the usual case: newer than anything indexed, one delta appended
		if [ -f "$_ri_d/.prev.$_ri_p.gz" ]; then
			gzip -cd <"$_ri_d/.prev.$_ri_p.gz" >"$_ri_w/p" 2>/dev/null
		else
			vs_state "$_ri_d" "$_ri_p" "$_ri_w/p"
		fi
		vs_diff "$_ri_w/p" "$_ri_s" | vs_put_delta "$_ri_d" "$_ri_t" || { rm -rf "$_ri_w"; return 1; }
		vs_put_prev "$_ri_d" "$_ri_t" "$_ri_s"
		rm -rf "$_ri_w"
		return 0
	fi

	## Older than something indexed: the snapshot after it (_ri_n) has its delta
	## against the one before, so both change. Done in a copy, swapped in whole.
	dbg "version store: $_ri_t goes before $_ri_n -- rewriting in a copy"
	_ri_c="$_ri_d.new.$$"
	rm -rf "$_ri_c"
	mkdir "$_ri_c" || { rm -rf "$_ri_w"; return 1; }
	for _ri_f in "$_ri_d"/* "$_ri_d"/.prev.*.gz "$_ri_d"/.repaired.*; do
		[ -f "$_ri_f" ] || continue
		ln "$_ri_f" "$_ri_c/" || { rm -rf "$_ri_c" "$_ri_w"; return 1; }
	done
	vs_state "$_ri_d" "$_ri_n" "$_ri_w/n"
	if [ -z "$_ri_p" ]; then
		## the earliest yet: it becomes the baseline
		rm -f "$_ri_c"/base.*.gz "$_ri_c/base.ts"
		vs_write_baseline "$_ri_c" "$_ri_s" || { rm -rf "$_ri_c" "$_ri_w"; return 1; }
		printf '%s\n' "$_ri_t" >"$_ri_c/base.ts"
	else
		vs_state "$_ri_d" "$_ri_p" "$_ri_w/p"
		vs_diff "$_ri_w/p" "$_ri_s" | vs_put_delta "$_ri_c" "$_ri_t" || { rm -rf "$_ri_c" "$_ri_w"; return 1; }
	fi
	vs_diff "$_ri_s" "$_ri_w/n" | vs_put_delta "$_ri_c" "$_ri_n" || { rm -rf "$_ri_c" "$_ri_w"; return 1; }
	rm -rf "$_ri_w"
	vs_swap "$_ri_d" "$_ri_c"
}

## Write this snapshot's rows into the location's store.
vs_record_snapshot() {          # <loc> <ts> <stats>
	_rs_d=$(vs_dir "$1")
	vs_recover "$_rs_d"
	need_dir "$_rs_d" || return 1
	vs_migrate "$1" || return 1
	vs_record_into "$_rs_d" "$2" "$3"
}

## A store written before the deltas were compressed has them against the WALK
## before, replayed from the baseline in name order -- which is what a lookup
## answered from, and what --all would have broken. Rebuilt once: each snapshot
## reconstructed in that old order and recorded afresh, which puts it in time.
vs_is_legacy() {
	[ -f "$1/.prev.gz" ] && return 0
	for _il_f in "$1"/d.*.tsv; do
		[ -f "$_il_f" ] && return 0
	done
	return 1
}
vs_migrate() {                  # <loc>
	_mg_d=$(vs_dir "$1")
	[ -f "$_mg_d/base.ts" ] || return 0
	vs_is_legacy "$_mg_d" || return 0
	vs_repair_deltas "$1"
	msg "version store of '$1': putting it in time order and compressing it (once)"
	_mg_c="$_mg_d.new.$$"
	rm -rf "$_mg_c"
	mkdir "$_mg_c" || return 1
	_mg_w=$(tmp_dir mg) || { rm -rf "$_mg_c"; return 1; }
	for _mg_b in "$_mg_d"/base.*.gz; do
		[ -f "$_mg_b" ] || continue
		gzip -cd "$_mg_b" 2>/dev/null
	done | LC_ALL=C sort >"$_mg_w/s"
	vs_record_into "$_mg_c" "$(cat "$_mg_d/base.ts")" "$_mg_w/s" || { rm -rf "$_mg_c" "$_mg_w"; return 1; }
	while IFS= read -r _mg_f; do
		[ -n "$_mg_f" ] || continue
		_mg_t=${_mg_f##*/d.}; _mg_t=${_mg_t%.gz}; _mg_t=${_mg_t%.tsv}
		{ vs_ranked 0 <"$_mg_w/s"; gzip -cdf <"$_mg_f" 2>/dev/null | vs_ranked 1; } | vs_fold >"$_mg_w/s2"
		mv -f "$_mg_w/s2" "$_mg_w/s"
		vs_record_into "$_mg_c" "$_mg_t" "$_mg_w/s" || { rm -rf "$_mg_c" "$_mg_w"; return 1; }
	done <<_EOF
$(vs_delta_files "$_mg_d")
_EOF
	for _mg_r in "$_mg_d"/.repaired.*; do
		[ -f "$_mg_r" ] && cp -p "$_mg_r" "$_mg_c/"
	done
	rm -rf "$_mg_w"
	vs_swap "$_mg_d" "$_mg_c"
}

## bucket + compress a full snapshot listing
vs_write_baseline() {
	_wb_d="$1"; _wb_stats="$2"
	_wb_tmp=$(tmp_dir base) || return 1
	## Bucket on the last two characters of the path. Written by SORTING on the
	## bucket and closing each file as the key changes: awk keeps every output
	## file open otherwise and runs out of descriptors long before 256 buckets,
	## which silently produced no baseline at all.
	## LC_ALL=C throughout: a real backup contains filenames that are not valid
	## UTF-8, and awk aborts on those in a UTF-8 locale -- which produced an empty
	## baseline while every command still reported success.
	_wb_err=$(tmp_file bkerr) || return 1
	LC_ALL=C awk -F'\t' '{
		n = length($1);
		if (n == 0) next;
		b = (n >= 2 ? substr($1, n - 1, 2) : $1);
		gsub(/[^0-9a-zA-Z]/, "_", b);
		if (b == "") b = "_";
		print b "\t" $0
	}' "$_wb_stats" 2>>"$_wb_err" | LC_ALL=C sort -k1,1 -s 2>>"$_wb_err" |
	LC_ALL=C awk -F'\t' -v t="$_wb_tmp" '
		$1 == "" { next }
		$1 != b { if (b != "") close(f); b = $1; f = t "/" b }
		f == "" { next }
		{ sub(/^[^\t]*\t/, ""); print > f }
		END { if (b != "") close(f) }
	' 2>>"$_wb_err"
	for _wb_bf in "$_wb_tmp"/*; do
		[ -f "$_wb_bf" ] || continue
		gzip -c "$_wb_bf" >"$_wb_d/base.$(basename "$_wb_bf").gz" 2>/dev/null
	done
	_wb_nb=0
	for _wb_bg in "$_wb_d"/base.*.gz; do
		[ -f "$_wb_bg" ] && _wb_nb=$(( _wb_nb + 1 ))
	done
	rm -rf "$_wb_tmp"
	if [ "$_wb_nb" -le 0 ]; then
		warn "the version baseline could not be written$([ -s "$_wb_err" ] && printf ': %s' "$(head -n 1 "$_wb_err")")"
		rm -f "$_wb_err"
		return 1
	fi
	rm -f "$_wb_err"
	dbg "version baseline: $_wb_nb buckets"
	return 0
}

## Snapshots that Time Machine has thinned, or macOS has purged, are no longer
## covered by the index and must stop being counted as such.
##
## Their DELTA cannot simply be deleted, though: each delta records changes
## against the snapshot before it, so removing one from the middle would make
## every later snapshot inherit the version before it. A purged snapshot's delta
## is squashed FORWARD into the next one instead -- the later row wins for a
## path both mention, and rows only the older delta had are carried over --
## which keeps the chain exact and still reclaims the space.
## Repair deltas written before removals were computed by path: a changed file
## was recorded as changed AND removed. Precise -- an absent row is dropped only
## where the SAME delta also has a real row for that path -- and idempotent, so
## a 25-hour index is mended rather than rebuilt. Only uncompressed deltas can
## hold such rows: every compressed one was computed by path.
VS_REPAIR=1
vs_repair_deltas() {
	_d=$(vs_dir "$1")
	[ -d "$_d" ] || return 0
	[ -f "$_d/.repaired.$VS_REPAIR" ] && return 0
	_fixed=0
	for _df in "$_d"/d.*.tsv; do
		[ -f "$_df" ] || continue
		_rt=$(tmp_file rep) || continue
		if awk -F'\t' '
				NR == FNR { if ($2 != "-") real[$1] = 1; next }
				$2 == "-" && ($1 in real) { dropped++; next }
				{ print }
				END { if (dropped > 0) printf "%d\n", dropped > "/dev/stderr" }
			' "$_df" "$_df" >"$_rt" 2>/dev/null; then
			mv -f "$_rt" "$_df"
			_fixed=$(( _fixed + 1 ))
		else
			rm -f "$_rt"
		fi
	done
	printf '%s\n' "$VS_REPAIR" >"$_d/.repaired.$VS_REPAIR" 2>/dev/null
	[ "$_fixed" -gt 0 ] && dbg "version store: checked $_fixed delta(s) for phantom removals"
	return 0
}

vs_prune() {
	_loc="$1"
	vs_recover "$(vs_dir "$_loc")"
	vs_repair_deltas "$_loc"
	vs_migrate "$_loc" || return 0
	_d=$(vs_dir "$_loc")
	_cov=$(index_covered_file "$_loc")
	[ -d "$_d" ] || [ -f "$_cov" ] || return 0
	_live=$(snap_names "$_loc" 2>/dev/null)
	[ -n "$_live" ] || return 0          # cannot tell -- leave everything alone

	## Scratch files go in the run's own directory, not inside $_d: a location
	## can have coverage from an earlier run and no version store yet, and
	## writing into a directory that does not exist failed the whole prune with
	## a shell error.
	_lf=$(tmp_file live) || return 0
	printf '%s\n' "$_live" | LC_ALL=C sort >"$_lf"
	_gone=""
	[ -f "$_cov" ] && _gone=$(LC_ALL=C sort "$_cov" | LC_ALL=C comm -23 - "$_lf")
	[ -n "$_gone" ] || { rm -f "$_lf"; return 0; }

	_n=0
	for _gts in $_gone; do
		[ -n "$_gts" ] || continue
		_n=$(( _n + 1 ))
		_gd=$(vs_delta_file "$_d" "$_gts")
		[ -f "$_gd" ] || continue
		## the next delta in time order, if there is one
		_next=$(vs_delta_ts "$_d" | LC_ALL=C awk -v g="$_gts" '$0 > g {print; exit}')
		if [ -n "$_next" ]; then
			_nd=$(vs_delta_file "$_d" "$_next")
			_later=$(tmp_file sqn) || continue
			_older=$(tmp_file sqo) || { rm -f "$_later"; continue; }
			gzip -cdf <"$_nd" >"$_later" 2>/dev/null
			gzip -cdf <"$_gd" >"$_older" 2>/dev/null
			LC_ALL=C awk -F'\t' '
				FILENAME == later { seen[$1] = 1; print; next }
				!($1 in seen) { print }
			' later="$_later" "$_later" "$_older" | LC_ALL=C sort -u |
				vs_put_delta "$_d" "$_next"
			rm -f "$_later" "$_older"
			dbg "version store: squashed the delta of purged $_gts into $_next"
		fi
		rm -f "$_gd"
	done

	## and stop claiming to cover what is not there
	if [ -f "$_cov" ]; then
		LC_ALL=C sort "$_cov" | LC_ALL=C comm -12 - "$_lf" >"$_cov.new" 2>/dev/null &&
			mv -f "$_cov.new" "$_cov"
		rm -f "$_cov.new"
	fi
	rm -f "$_lf"
	dbg "version store: $_n snapshot(s) no longer exist and were pruned from '$_loc'"
	return 0
}

vs_file() { printf '%s/index/versions.tsv\n' "$(cache_write_dir)"; }

## The stores of lookup answers written by THIS generation of the path logic,
## one path per line. Everything that reads them goes through here: a store
## from another generation is never read -- a non-root run cannot discard
## root's, and must not believe it either.
vs_current_files() {
	for _d in $(cache_read_dirs); do
		[ -f "$_d/index/versions.tsv" ] || continue
		[ "$(cat "$_d/index/versions.gen" 2>/dev/null)" = "$VS_GENERATION" ] || continue
		printf '%s\n' "$_d/index/versions.tsv"
	done
	return 0
}

## Discard a store written by a different generation -- where this run may:
## one it cannot write is left to its owner, and is not read meanwhile.
vs_check_generation() {
	for _d in $(cache_read_dirs); do
		[ -f "$_d/index/versions.tsv" ] || continue
		[ "$(cat "$_d/index/versions.gen" 2>/dev/null)" = "$VS_GENERATION" ] && continue
		[ -w "$_d/index" ] || continue
		dbg "version store in $_d was written by another generation than $VS_GENERATION -- discarding it"
		rm -f "$_d/index/versions.tsv" 2>/dev/null
		{ printf '%s\n' "$VS_GENERATION" >"$_d/index/versions.gen"; } 2>/dev/null || true
	done
	return 0
}

vs_lookup() {
	_loc="$1"; _ts="$2"; _p="$3"
	vs_check_generation
	for _f in $(vs_current_files); do
		_hit=$(awk -F'\t' -v l="$_loc" -v t="$_ts" -v p="$_p" \
			'$1 == l && $2 == t && $3 == p { printf "%s\t%s\t%s\n", $4, $5, $6; exit }' "$_f")
		[ -n "$_hit" ] && { printf '%s\n' "$_hit"; return 0; }
	done
	return 1
}

## vs_put reads rows from stdin: ts <TAB> path <TAB> inode <TAB> size <TAB> mtime
vs_put() {
	_loc="$1"
	vs_check_generation
	_f=$(vs_file)
	need_dir "$(dirname "$_f")" || return 1
	_new=$(tmp_file vs) || return 1
	awk -F'\t' -v l="$_loc" '{printf "%s\t%s\t%s\t%s\t%s\t%s\n", l, $1, $2, $3, $4, $5}' >"$_new"
	{
		[ -f "$_f" ] && cat "$_f"
		cat "$_new"
	} | sort -u | atomic_write "$_f" 2>/dev/null || dbg "version store not writable: $_f"
	{ printf '%s\n' "$VS_GENERATION" >"$(dirname "$_f")/versions.gen"; } 2>/dev/null || true
	rm -f "$_new"
	return 0
}

vs_covered_count() {
	_loc="$1"
	for _f in $(vs_current_files); do
		awk -F'\t' -v l="$_loc" '$1 == l {seen[$2] = 1} END {print length(seen)}' "$_f"
		return 0
	done
	printf '0\n'
	return 0
}

#############################################################################
## THE SEARCH INDEX  (locate(1) machinery: no new format, no daemon)
#############################################################################

## The name index is EXPENSIVE -- a walk of every file in every snapshot -- so
## it exists once, in the shared directory, written by root alone: a non-root
## walk also sees only what that user may read, so a private index would be
## an incomplete one. A cache is cheap and every user keeps their own.
index_dir() { printf '%s/index\n' "$CACHE_DIR"; }

## Refuse in one line, naming the command to run as root, before anything is
## walked or written -- rather than building a private, incomplete copy.
index_writable() {
	need_dir "$(index_dir)" >/dev/null 2>&1
	[ -w "$(index_dir)" ] && return 0
	err "$(index_dir) is the shared name index: needs root -- rerun as root: $US ${1:-}"
}

## The locate build tools ship in /usr/libexec and are NOT on PATH. Calling
## them by bare name exits 127, which would leave index cheerfully
## reporting success while building nothing at all.
locate_tool() {
	if command -v "$1" >/dev/null 2>&1; then
		command -v "$1"
		return 0
	fi
	if [ -x "/usr/libexec/$1" ]; then
		printf '/usr/libexec/%s\n' "$1"
		return 0
	fi
	return 1
}

## every database to query for a location, colon-joined.
## The system database (/var/db/locate.database) is THIS Mac's live disk, so it
## belongs to `local` alone. Added for every location it answered for backups
## it has nothing to do with: on ada, a search in horse's store -- which ada
## had never indexed -- listed ada's own /Applications as if they were in
## horse's history. A store is searched through its own index or not at all.
index_dbs() {
	_loc="$1"; _list=""
	[ "$(loc_target "$_loc")" = "local" ] && [ -f /var/db/locate.database ] &&
		_list="/var/db/locate.database"
	for _f in "$(index_dir)/$_loc.db" "$(index_dir)/$_loc".inc.*.db; do
		[ -f "$_f" ] || continue
		if [ -z "$_list" ]; then _list="$_f"; else _list="$_list:$_f"; fi
	done
	printf '%s\n' "$_list"
	return 0
}

index_covered_file() { printf '%s/%s.covered\n' "$(index_dir)" "$1"; }
index_waiting_file() { printf '%s/%s.waiting\n' "$(index_dir)" "$1"; }

## The next free increment name for a location, CLAIMED, not merely found.
## Two indexers run at once as a matter of course -- the --all walk and the
## daemon indexing the backup that just finished -- and both looking for the
## first name that does not exist lets both pick it: one increment then
## overwrites the other while .covered says both snapshots are indexed, so
## find quietly loses the paths of one of them. noclobber makes the create
## atomic, so the loser takes the next number instead.
index_claim_increment() {
	_ici_n=0
	while [ "$_ici_n" -lt 100 ]; do
		_ici_f="$1/$2.inc.$(printf '%02d' "$_ici_n").db"
		if ( set -C; : >"$_ici_f" ) 2>/dev/null; then
			printf '%s\n' "$_ici_f"
			return 0
		fi
		_ici_n=$(( _ici_n + 1 ))
	done
	return 1
}

## How long an index run has been waiting for a Time Machine backup, or
## nothing when none is. The marker carries the waiter's pid, and ps answers
## for it rather than kill -0: the indexer runs as root, and kill -0 from
## anyone else answers "not permitted", which reads exactly like "not running".
index_waiting_age() {
	_iwa_f=$(index_waiting_file "$1")
	[ -f "$_iwa_f" ] || return 1
	read -r _iwa_pid _iwa_at <"$_iwa_f" 2>/dev/null || return 1
	ps -p "${_iwa_pid:-0}" >/dev/null 2>&1 || return 1
	printf '%s\n' "$(( $(now_epoch) - ${_iwa_at:-0} ))"
}

## How long since this location was last indexed. The .covered file is
## rewritten by every snapshot indexed, so its mtime IS the answer -- no second
## bookkeeping file to keep in step with it. Never indexed reads as the whole
## epoch, which is older than any interval anyone can configure.
index_age() {
	## the shared index is the only one (see index_dir)
	_ia_m=0
	if [ -f "$(index_dir)/$1.covered" ]; then
		_ia_m=$(stat -f '%m' "$(index_dir)/$1.covered" 2>/dev/null || echo 0)
	fi
	[ "$_ia_m" -gt 0 ] || { now_epoch; return 0; }
	printf '%s\n' "$(( $(now_epoch) - _ia_m ))"
}

## the snapshots a location's index covers, as " ts ts ts " -- ONE line, so a
## plain substring match answers membership and awk -v carries it safely
index_covered_list() {
	printf ' %s\n' "$(unique_cache_dump "$1" | awk 'NF {printf "%s ", $1}')"
}

## The snapshot an index run is walking for LOCATION right now, as
## "<ts> <seconds-in>", or nothing. Read from the mount records: an indexer
## mount whose process is still alive -- the same test the sweep makes.
index_in_progress() {
	while IFS="$(printf '\t')" read -r _ip_id _ip_loc _ip_mp _ip_made _ip_ttl _ip_pid _ip_flags; do
		[ "${_ip_loc:-}" = "$1" ] || continue
		indexer_still_running "${_ip_flags:-}" "${_ip_pid:-}" || continue
		printf '%s %s\n' "${_ip_mp##*/}" "$(( $(now_epoch) - ${_ip_made:-0} ))"
		return 0
	done <<_EOF
$(mounts_read_all)
_EOF
	return 1
}

## bytes of ONE location's index on disk -- its database, the increments not
## folded in yet, the coverage record and the version store -- across every
## directory it is read from
index_loc_bytes() {
	## every path in ONE du: one per file was 15 du and 15 awk for one row.
	## The handle is saved first -- set -- below reuses $1 for the path list.
	_ilb_h="$1"
	set --
	_ilb_d=$(index_dir)
	for _ilb_p in "$_ilb_d/$_ilb_h.db" "$_ilb_d/$_ilb_h".inc.*.db \
	              "$_ilb_d/$_ilb_h.covered" "$_ilb_d/$_ilb_h.versions"; do
		[ -e "$_ilb_p" ] && set -- "$@" "$_ilb_p"
	done
	if [ "$#" -eq 0 ]; then
		printf '0\n'
		return 0
	fi
	du -sk "$@" 2>/dev/null | awk '{ s += $1 } END { print s * 1024 }'
}

## bytes of index on disk
index_size_bytes() {
	_is_b=0
	[ -d "$(index_dir)" ] &&
		_is_b=$(du -sk "$(index_dir)" 2>/dev/null | awk '{print $1 * 1024}')
	printf '%s\n' "${_is_b:-0}"
}

## Is there a backup this location's index has not seen? Opted in, reachable,
## and its newest snapshot not covered yet. Reachability is checked WITHOUT
## mounting: a daemon must not spin a disk up that POST_BACKUP has just parked,
## and an index is never urgent enough to justify that. Call it in a subshell:
## loc_target sets the same scratch variables its callers use.
index_has_new() {
	_ih_h="$1"
	loc_indexes "$_ih_h" || return 1
	loc_reachable "$_ih_h" || return 1
	_ih_new=$(snap_names "$_ih_h" 2>/dev/null | tail -n 1)
	[ -n "$_ih_new" ] || return 1
	## covered already? then there is nothing new, whatever the clock says
	unique_cache_dump "$_ih_h" |
		awk -F'\t' -v t="$_ih_new" '$1 == t {f = 1} END {exit(f ? 0 : 1)}' && return 1
	return 0
}

## Should a DAEMON index it now? Everything index_has_new asks, plus: never
## while Time Machine is working on the same disk -- the walk pins one snapshot
## at a time and its thinning would block on it -- and, when nothing else paces
## this, no more often than INDEX_INTERVAL. Call it in a subshell.
index_is_due() {
	index_has_new "$1" || return 1
	tm_backup_running && return 1
	## Time Machine's own schedule already paces this: a finished run IS the
	## trigger, so the interval must not hold the index back a further day.
	tm_autobackup_on && return 0
	_iu_iv=$(parse_interval "$(loc_param "$1" INDEX_INTERVAL)") || _iu_iv=86400
	[ -n "$_iu_iv" ] || _iu_iv=86400
	[ "$(index_age "$1")" -ge "$_iu_iv" ]
}

## --all walks every snapshot, mounting one at a time for minutes, and Time
## Machine cannot thin the one that is mounted. Writing to the same disk at the
## same time makes both slow, so a walk does not START a snapshot while a
## backup runs: it says so and waits for it. Ctrl-C is the way out -- an
## interrupted walk loses nothing, and the next one takes up where it stopped.
## The DAEMON's guard is index_is_due, which SKIPS rather than waits: it has a
## next time, a walk asked for by hand does not.
index_wait_for_backup() {
	tm_backup_running || return 0
	_iwb_w0=$(now_epoch)
	## 0 is NO bound, and it is the default. The attach wait this is modelled
	## on gives up because a long wait there means a stuck hdiutil -- a fault;
	## a Time Machine backup running for hours is not a fault, it is the thing
	## being waited for, so a bound would end an overnight walk for doing
	## exactly what it was told to. Ctrl-C is the bound instead, and a value
	## that is not a duration is read as none rather than guessed at.
	case "${INDEX_BACKUP_MAX_WAIT:-none}" in
		none|"") _iwb_max=0 ;;
		*) _iwb_max=$(parse_interval "$INDEX_BACKUP_MAX_WAIT") || _iwb_max=0 ;;
	esac
	_iwb_poll=$(parse_interval "${INDEX_BACKUP_POLL:-5m}") || _iwb_poll=300
	[ "$_iwb_poll" -ge 1 ] || _iwb_poll=1
	warn "$1: a Time Machine backup is running -- waiting for it to finish before the next snapshot, so the walk does not block its thinning. Ctrl-C is safe."
	## so status can say "waiting" instead of "idle": nothing is mounted
	## during the wait, which is the state it otherwise reads that from
	printf '%s %s\n' "$$" "$_iwb_w0" >"$(index_waiting_file "$1")" 2>/dev/null
	while tm_backup_running; do
		_iwb_waited=$(( $(now_epoch) - _iwb_w0 ))
		[ "$_iwb_max" -gt 0 ] && [ "$_iwb_waited" -ge "$_iwb_max" ] &&
			err "waited $(human_secs "$_iwb_waited") for the Time Machine backup to finish and it is still running (INDEX_BACKUP_MAX_WAIT=$INDEX_BACKUP_MAX_WAIT) -- index once it has, or set it to none"
		[ "$_iwb_waited" -gt 0 ] &&
			minor "the backup is still running, $(human_secs "$_iwb_waited") so far -- waiting"
		sleep "$_iwb_poll"
	done
	rm -f "$(index_waiting_file "$1")"
	minor "the backup finished after $(human_secs "$(( $(now_epoch) - _iwb_w0 ))") -- walking on"
}

## Everything indexed FOR one location: the consolidated db, the increments not
## folded in yet, the record of which snapshots are covered, and the version
## store built on the same walk. Only this location's -- never the directory.
index_rm() {
	_ir_d=$(index_dir)
	_ir_n=0
	for _ir_f in "$_ir_d/$1.db" "$_ir_d/$1".inc.*.db "$_ir_d/$1.covered"; do
		[ -f "$_ir_f" ] || continue
		rm -f "$_ir_f" 2>/dev/null && _ir_n=$(( _ir_n + 1 ))
	done
	if [ -d "$(vs_dir "$1")" ]; then
		rm -rf "$(vs_dir "$1")" 2>/dev/null && _ir_n=$(( _ir_n + 1 ))
	fi
	printf '%s\n' "$_ir_n"
	return 0
}

## every snapshot of a location the index already covers
unique_cache_dump() {
	[ -f "$(index_dir)/$1.covered" ] && cat "$(index_dir)/$1.covered" 2>/dev/null
	return 0
}

index_covered_count() {
	unique_cache_dump "$1" | awk -F'\t' '{seen[$1] = 1} END {print length(seen) + 0}'
}

index_mark_covered() {
	_loc="$1"; _ts="$2"
	_f=$(index_covered_file "$_loc")
	need_dir "$(dirname "$_f")" || return 1
	_old=""
	[ -f "$_f" ] && _old=$(awk -F'\t' -v t="$_ts" '$1 != t' "$_f" 2>/dev/null)
	{
		[ -n "$_old" ] && printf '%s\n' "$_old"
		printf '%s\n' "$_ts"
	} | atomic_write "$_f" 2>/dev/null
	return 0
}

#############################################################################
## status
#############################################################################

## An empty cell is a question -- why is there nothing, and what can I do about
## it -- and a bare "-" answers neither. Every unexplained "-" in a row carries
## that row's number, and the answer goes under the table.
##
## ONE number per row, not per cell: a store that is not here has no snapshots
## AND no free space, and saying so twice in one line is noise. Reasons given
## for the same row are joined into its one note.
## Never a subshell: the numbering has to survive back into the row loop.
## A footnote number as superscript digits: "-¹" in the cell, "¹ horse: ..."
## under the table -- one column per digit, where "(1)" took three.
superscript() {                 # <number>
	_ss_n="$1"; _ss_o=""
	while [ -n "$_ss_n" ]; do
		case "$_ss_n" in
			0*) _ss_o="${_ss_o}⁰" ;; 1*) _ss_o="${_ss_o}¹" ;; 2*) _ss_o="${_ss_o}²" ;;
			3*) _ss_o="${_ss_o}³" ;; 4*) _ss_o="${_ss_o}⁴" ;; 5*) _ss_o="${_ss_o}⁵" ;;
			6*) _ss_o="${_ss_o}⁶" ;; 7*) _ss_o="${_ss_o}⁷" ;; 8*) _ss_o="${_ss_o}⁸" ;;
			9*) _ss_o="${_ss_o}⁹" ;;
		esac
		_ss_n=${_ss_n#?}
	done
	printf '%s' "$_ss_o"
}

status_footnote() {             # <text>; sets FN_MARK, appends to this row's note
	if [ -z "${FN_MARK:-}" ]; then
		STATUS_FN_N=$(( ${STATUS_FN_N:-0} + 1 ))
		FN_MARK=$(superscript "$STATUS_FN_N")
		FN_ROW="$1"
	else
		FN_ROW="$FN_ROW · $1"
	fi
}

## The space a destination had when it was last measured: "<epoch> <TAB> used
## <TAB> free", from the usage series -- the numbers the growth line in the
## footer already uses, so a detached disk's cell need not claim it cannot know.
usage_last() {                  # <handle>
	usage_series "$1" | tail -n 1 |
		LC_ALL=C awk -F'\t' '$1 > 0 && $2 != "" && $3 != "" {printf "%s\t%s\t%s\n", $1, $2, $3; f = 1}
			END {exit(f ? 0 : 1)}'
}

## called once the row is built, with the handle the reasons belong to
status_footnote_flush() {       # <handle>
	if [ -n "${Q_ROW:-}" ]; then
		STATUS_Q_TEXT="${STATUS_Q_TEXT:-}$Q_MARKS $1: $Q_ROW
"
	fi
	Q_ROW=""; Q_MARKS=""
	[ -n "${FN_ROW:-}" ] || return 0
	STATUS_FN_TEXT="${STATUS_FN_TEXT:-}$FN_MARK $1: $FN_ROW
"
	FN_ROW=""
	return 0
}

## A "?" or "??" is not an unknown -- it is a real value that is not today's --
## but the reader still needs to know what brings today's back. One line per
## row, naming the marks it carries and what removes them.
status_qmark() {                # <marks> <text>
	case " ${Q_MARKS:-} " in *" $1 "*) : ;; *) Q_MARKS="${Q_MARKS:+$Q_MARKS }$1" ;; esac
	Q_ROW="${Q_ROW:+$Q_ROW · }$2"
}

## How long opening this store took the last time anyone did, if it is known --
## from the record alone, never by reading the bands: a status stays instant.
status_open_cost() {            # <target>
	_soc_s=$(attach_measured "$1" 0 2>/dev/null) || return 1
	printf ' (about %s, once)' "$(human_secs "$_soc_s")"
}

## Why a READABLE store shows no backups. A folder that holds sparsebundles is
## not an empty store: Time Machine writes INSIDE one, so the location is the
## folder they sit in and the bundle itself is what my-tm reads. Saying "Time
## Machine has not written one here" about such a folder was a cause invented
## from an absence (macado, 2026-11-03: 843G of them sitting right there).
status_empty_store_why() {      # <target>
	_esw_t="$1"
	_esw_n=0; _esw_names=""
	for _esw_f in "$_esw_t"/*.sparsebundle; do
		[ -e "$_esw_f" ] || continue
		_esw_n=$(( _esw_n + 1 ))
		if [ "$_esw_n" -le 3 ]; then
			_esw_names="${_esw_names:+$_esw_names, }$(basename "$_esw_f")"
		elif [ "$_esw_n" = 4 ]; then
			_esw_names="$_esw_names, ..."
		fi
	done
	if [ "$_esw_n" = 0 ]; then
		printf '%s\n' "the store is readable but holds no backups yet -- Time Machine has not written one here. $US backup runs one"
		return 0
	fi
	## over a share my-tm reads the bundle where it is STORED, so the command it
	## names here is the one `add` itself names when it refuses a share path
	if _esw_nv=$(network_volume_of "$_esw_t"); then
		_esw_h=$(network_mount_host "$_esw_nv")
		printf '%s\n' "no backups of its OWN -- it is the folder that holds $_esw_n sparsebundle(s) ($_esw_names), and Time Machine writes INSIDE one. It comes over a share from ${_esw_h:-another host}, so read the bundle where it is stored: $US add ${_esw_h:-<host>}:<path on ${_esw_h:-that host}>/<NAME>.sparsebundle"
		return 0
	fi
	printf '%s\n' "no backups of its OWN -- it is the folder that holds $_esw_n sparsebundle(s) ($_esw_names), and Time Machine writes INSIDE one. Register the bundle itself: $US add $_esw_t/<NAME>.sparsebundle"
}

cmd_status() {
	_only="${1:-}"
	if [ -n "$_only" ]; then
		_only=$(loc_resolve "$_only" adhoc) || err "$(no_such_location "$1")"
	fi
	_ix_lines=""
	_locs=$(locations_all)
	[ -n "$_locs" ] || { note "no locations. Add one: $US add <FOLDER> [<HANDLE>]"; return 0; }

	## Open every store BEFORE the table starts: mounting one prints a line, and
	## a line printed between the header and a row splits the table in half.
	while IFS="$(printf '\t')" read -r _h _t _idir; do
		[ -n "${_h:-}" ] || continue
		[ -n "$_only" ] && [ "$_h" != "$_only" ] && continue
		## never ATTACH for a status line: opening a sparsebundle on a share costs
		## a minute, and `my-tm` with no arguments must stay instant. It is shown
		## from what is already known, marked "?" like any store we cannot see.
		[ "$(loc_kind "$_h")" = "image" ] && continue
		loc_open "$_h" || true
	done <<_EOF
$_locs
_EOF

	## the LOC column is as wide as the widest handle: truncating a handle would
	## make the one word the reader has to type back unusable
	_w=$(printf '%s\n' "$_locs" | awk -F'\t' '{if (length($1) > m) m = length($1)} END {print (m < 3 ? 3 : m)}')
	## rows are collected and aligned at the end: a column sized to its widest
	## value, not guessed. Collected in a variable, not piped, because this loop
	## also gathers the per-location index lines printed below the table.
	_tbl="LOC	DESTINATION	SNAPS	SPAN	LAST	USED/FREE	INDEXED	INDEX	PER SNAP"
	_now=$(now_epoch)
	STATUS_FN_N=0; STATUS_FN_TEXT=""; STATUS_Q_TEXT=""; _run_lines=""
	_has_prior_backup=0
	## every read this status makes of ANOTHER Mac asks for that Mac's cached
	## table only (remote_snap_names): a status opens nothing, here or there
	STATUS_READ=1
	while IFS="$(printf '\t')" read -r _h _t _idir; do
		[ -n "${_h:-}" ] || continue
		[ -n "$_only" ] && [ "$_h" != "$_only" ] && continue

		_dest="$_t"
		[ "$_t" = "local" ] && _dest="/ + /System/Volumes/Data"
		_snaps="-"; _span="-"; _last="-"; _space="-"; _mark=""

		FN_MARK=""; FN_ROW=""; Q_MARKS=""; Q_ROW=""
		if [ "$(loc_kind "$_h")" = "image" ] && image_mountpoint "$_t" >/dev/null 2>&1; then
			## ALREADY attached -- by a command, or the Mac backing up into it --
			## so it is read live like a disk: nothing is opened for this line
			_rows=$(snapshots_get "$_h")
		elif [ "$(loc_kind "$_h")" = "image" ]; then
			## an image is never attached here (see above), and rarely needs to
			## be: Time Machine keeps the list of what is in it beside the image,
			## and a bundle nobody has written to since it was read still holds
			## exactly that table
			if _rows=$(image_history "$_h" "$_t"); then
				dbg "status: '$_h' from the snapshot list beside the image"
			elif _rows=$(snapshots_cached_only "$_h") && [ -n "$_rows" ] &&
			     image_unchanged_since_read "$_t"; then
				dbg "status: '$_h' unchanged since its table was read"
			elif [ -n "$_rows" ]; then
				_mark="?"
				status_qmark "?" "the table as last read -- the sparsebundle is not attached. To see it live: $US ls $_h$(status_open_cost "$_t")"
			else
				status_footnote "nothing has been read from it yet, and a status never attaches a sparsebundle -- it would take minutes. Read it once with: $US ls $_h$(status_open_cost "$_t")"
				_mark="$FN_MARK"
			fi
		elif loc_ready "$_h"; then
			_rows=$(snapshots_get "$_h")
			if [ -z "$_rows" ]; then
				_rerr=$(remote_read_err "$_h")
				if is_remote_target "$_t" && [ -n "$_rerr" ]; then
					status_footnote "reading it on $(remote_host "$_t") failed: $_rerr -- my-tm may have moved there, as root: $US --install $(remote_host "$_t") go"
				elif is_remote_target "$_t"; then
					status_footnote "$(remote_host "$_t") has not read it yet, and a status never makes it open the store -- it could take minutes there. Read it once with: $US ls $_h"
				elif [ "$_t" = "local" ]; then
					status_footnote "this Mac keeps no local snapshots right now -- Time Machine makes them only while it is backing THIS Mac up, so a Mac that backs nothing up, or that is only a backup target for others, has none. my-tm can take them itself: $US fs-snap takes one now, FS_SNAP_INTERVAL=1h in the config keeps taking them"
				else
					status_footnote "$(status_empty_store_why "$_t")"
				fi
				_mark="$FN_MARK"
			fi
		else
			## not attached (ejected, unplugged, network destination): show the
			## last known table marked "?", never nothing -- a disk that has not
			## been written to for weeks is the thing status exists to surface
			_rows=$(snapshots_cached_only "$_h")
			if [ -n "$_rows" ]; then
				_mark="?"
				if is_remote_target "$_t"; then
					status_qmark "?" "the table as last read -- $(remote_host "$_t") is not answering; it is read live again as soon as it is"
				else
					status_qmark "?" "the table as last read -- the destination is not attached; attach it (or mount it) and it is read live"
				fi
			elif is_remote_target "$_t"; then
				status_footnote "$(remote_host "$_t") is not answering, and its snapshots were never listed -- try again when that Mac is up, or: $US ls $_h"
				_mark="$FN_MARK"
			else
				status_footnote "the destination is not attached and its snapshots were never listed -- plug it in (or mount it), then: $US ls $_h"
				_mark="$FN_MARK"
			fi
		fi
		if [ -n "$_rows" ]; then
			_snaps=$(printf '%s\n' "$_rows" | count_lines)
			_sorted=$(printf '%s\n' "$_rows" | sort -t"$(printf '\t')" -k3,3n)
			_first=$(printf '%s\n' "$_sorted" | head -n 1 | awk -F'\t' '{print $2}')
			_lastts=$(printf '%s\n' "$_sorted" | tail -n 1 | awk -F'\t' '{print $2}')
			_lastep=$(printf '%s\n' "$_sorted" | tail -n 1 | awk -F'\t' '{print $3}')
			_span="${_first%-*}..${_lastts%-*}"
			_span=$(printf '%s' "$_span" | cut -c1-24)
			[ -n "$_lastep" ] && _last=$(human_age $(( _now - _lastep )))
		fi
		## USED/FREE is the DESTINATION's volume. There are two honest reasons
		## for it to be empty and they are different problems: a location with
		## no volume of its own, and one whose disk is not here to be measured.
		if [ "$_t" != "local" ] && [ -d "$_t" ]; then
			_space=$(df -k "$_t" 2>/dev/null | awk 'NR == 2 {printf "%s/%s\n", $3 * 1024, $4 * 1024}')
			_used=$(human_bytes "${_space%%/*}")
			_free=$(human_bytes "${_space##*/}")
			_space="$_used/$_free"
		elif [ "$_t" = "local" ]; then
			## local snapshots live ON the Data volume, and its free space is what
			## decides how long macOS keeps them -- they are purged as it fills
			_space=$(df -k /System/Volumes/Data 2>/dev/null | awk 'NR == 2 {printf "%s/%s\n", $3 * 1024, $4 * 1024}')
			if [ -n "$_space" ]; then
				_space="$(human_bytes "${_space%%/*}")/$(human_bytes "${_space##*/}")"
			else
				status_footnote "the Data volume its snapshots live on could not be measured (df /System/Volumes/Data)"
				_space="-$FN_MARK"
			fi
		elif is_remote_target "$_t"; then
			status_footnote "its free space is $(remote_host "$_t")'s to report -- ask it there: ssh $(remote_host "$_t") my-tm"
			_space="-$FN_MARK"
		elif _ul=$(usage_last "$_h"); then
			## Away, but measured before: that value, marked "??" -- a remembered
			## number, not a live one -- and said so under the table, with WHEN,
			## because a two-week-old free space is a different claim from today's.
			_space="$(human_bytes "$(printf '%s' "$_ul" | cut -f2)")/$(human_bytes "$(printf '%s' "$_ul" | cut -f3)")??"
			status_qmark "??" "the space as measured $(human_age $(( _now - $(printf '%s' "$_ul" | cut -f1) ))) ago -- attach the destination and it is measured live"
		elif [ -n "${FN_MARK:-}" ]; then
			## the row's note already says the destination is away, which is all
			## there is to say about its space too -- the cell shares the mark
			_space="-$FN_MARK"
		else
			status_footnote "its free space cannot be measured while the destination is away, and it never was -- attach it once and it is remembered"
			_space="-$FN_MARK"
		fi
		## INDEXED answers two questions at once: whether this location is
		## indexed at all, and -- when it is -- how far behind the index has
		## fallen. "no" and "0/74" are different problems with different fixes.
		if ( loc_indexes "$_h" ); then
			## count only covered snapshots that still EXIST: a covered entry for
			## one thinned away since is not coverage of anything
			_covs=$(index_covered_list "$_h")
			_ncov=$(printf '%s\n' "$_rows" | awk -F'\t' -v c="$_covs" 'NF && index(c, " " $2 " ") {n++} END {print n+0}')
			_prog=$(index_in_progress "$_h") || _prog=""
			if [ "$_snaps" = "-" ]; then
				_ixd="yes"
			else
				_ixd="$_ncov/$_snaps"
			fi
			[ -n "$_prog" ] && _ixd="$_ixd now"
			## what the cell cannot say: is anything happening, and will the rest
			## ever be covered without being asked
			if [ -n "$_prog" ]; then
				_ixs="walking $(ts_display "${_prog% *}") now, $(human_age "${_prog#* }") in"
			elif _ixw=$(index_waiting_age "$_h"); then
				_ixs="waiting for a Time Machine backup, $(human_age "$_ixw") so far"
			elif [ -n "$(printf '%s' "$_covs" | tr -d ' ')" ]; then
				_ixs="idle, last indexed $(human_age "$(index_age "$_h")") ago"
			else
				_ixs="idle, not indexed yet"
			fi
			if [ -f "$JOBS_DIR/$MAINT_JOB.plist" ]; then
				_ixs="$_ixs · new backups follow automatically"
			else
				_ixs="$_ixs · new backups: $US index $_h"
			fi
			if [ "$_snaps" != "-" ]; then
				_rest=$(( _snaps - _ncov ))
				[ -n "$_prog" ] && _rest=$(( _rest - 1 ))
				[ "$_rest" -gt 0 ] && _ixs="$_ixs · $_rest more only with: $US index $_h --all"
			fi
			_ix_lines="$_ix_lines
$_h index: $_ixs"
		else
			_ixd="no"
		fi
		## what the index costs here, whatever INDEXED says: a location that was
		## no-index'ed keeps its index, and still takes the space
		_ixb=$(index_loc_bytes "$_h")
		_ixsz="-"; _ixper="-"
		if [ "$_ixb" -gt 0 ]; then
			_ixsz=$(human_bytes "$_ixb")
			_ixn=$(index_covered_count "$_h")
			[ "$_ixn" -gt 0 ] && _ixper=$(human_bytes $(( _ixb / _ixn )))
			## while the index covers only part of the store, say roughly what the
			## whole would take: the per-snapshot average times every snapshot.
			## Marked ~ -- it is linear, and the index is a union that shares
			## unchanged paths between snapshots, so it tends to run high
			case "$_snaps" in
				''|*[!0-9]*) : ;;
				*) [ "$_ixn" -gt 0 ] && [ "$_ixn" -lt "$_snaps" ] &&
					_ixsz="$_ixsz / ~$(human_bytes $(( _ixb * _snaps / _ixn )))" ;;
			esac
		fi
		status_footnote_flush "$_h"
		if [ "$_t" != "local" ]; then
			if [ -n "$_rows" ]; then
				_has_prior_backup=1
			elif usage_series "$_h" | LC_ALL=C awk -F'\t' '$4 + 0 > 0 { f = 1 } END { exit !f }'; then
				_has_prior_backup=1
			fi
		fi
		if [ "$(loc_kind "$_h")" = "image" ] && _run=$(image_running "$_t"); then
			_run_lines="${_run_lines}$_h: Time Machine says $_run
"
		fi
		_tbl="$_tbl
$_h	$_dest	$_snaps	$_span	$_last$_mark	$_space	$_ixd	$_ixsz	$_ixper"
	done <<_EOF
$_locs
_EOF
	printf '%s\n' "$_tbl" | table_align "llrlrrlrr"

	## the marks in the table, answered: "?" is a table remembered from when the
	## destination was last seen, "??" a free space remembered the same way --
	## both are real numbers, just not today's, and the reader is told whose
	## Under the table, each line starts with the mark it answers -- "?", "??"
	## or a superscript number -- so the eye goes from the cell straight to its
	## answer; a "-->" in front only stood between them. Each says what the
	## mark means for that row AND what removes it.
	## (the same stream as note(), which the footer lines around them use)
	while IFS= read -r _fn_line; do
		[ -n "$_fn_line" ] || continue
		printf '%s\n' "$_fn_line"
	done <<_FNEOF
$STATUS_Q_TEXT$STATUS_FN_TEXT
_FNEOF
	if [ -z "$_only" ] && _tmr=$(tm_running_status "$_has_prior_backup" "$DATA_VOL_USED_BYTES"); then
		_run_lines="${_run_lines}${_tmr}
"
	fi
	while IFS= read -r _run; do
		[ -n "$_run" ] && note "$_run"
	done <<_RUNEOF
$_run_lines
_RUNEOF

	## locations the jobs cannot see into, each named once with the setting that
	## would change it -- nothing for any other location
	while IFS="$(printf '\t')" read -r _nh _nt _ni; do
		[ -n "$_nh" ] || continue
		[ -n "$_only" ] && [ "$_nh" != "$_only" ] && continue
		( jobs_blind_on "$_nh" ) &&
			note "$_nh is on a network volume the jobs cannot see into: not in $(tm_root), no daily checks -- JOBS_RUN_WITH_FULL_DISK_ACCESS=1"
	done <<_EOF
$_locs
_EOF

	locations_user_file_note

	## footer: what the caches cost, and whether the index is behind
	_csize="-"
	_cf=$(snapshots_cache_file)
	[ -f "$_cf" ] && _csize=$(human_bytes "$(wc -c <"$_cf" | tr -d ' ')")
	_isize="-"
	_isb=$(index_size_bytes)
	[ "$_isb" -gt 0 ] && _isize=$(human_bytes "$_isb")
	_scanned=""
	if [ -f "$_cf" ]; then
		_sa=$(( $(now_epoch) - $(stat -f '%m' "$_cf" 2>/dev/null || now_epoch) ))
		_scanned=" · scanned $(human_age "$_sa") ago"
	fi
	## the store is open right here, so a sample costs one df
	for _uh in $(printf '%s\n' "$_locs" | awk -F'\t' '{print $1}'); do
		usage_sample "$_uh"
	done
	## the footer's own dashes: a size nobody has paid yet, not a missing number
	[ "$_csize" = "-" ] && _csize="- (nothing read yet)"
	[ "$_isize" = "-" ] && _isize="- (nothing indexed yet)"
	note "cache $_csize · index $_isize$_scanned"
	while IFS= read -r _il; do
		[ -n "$_il" ] && note "$_il"
	done <<_EOF
$_ix_lines
_EOF

	## how to change the INDEXED column -- each half only where it applies, so a
	## setup with everything already indexed is not told how to opt in
	_ix_on=""; _ix_off=""
	for _ixh in $(printf '%s\n' "$_locs" | awk -F'\t' '{print $1}'); do
		[ -n "$_only" ] && [ "$_ixh" != "$_only" ] && continue
		if ( loc_indexes "$_ixh" ); then
			_ix_on="$_ix_on $_ixh"
		else
			_ix_off="$_ix_off $_ixh"
		fi
	done
	## named for the columns it explains: INDEX and PER SNAP are empty for these
	## locations for this reason, which is the last unexplained "-" in the table
	[ -n "$_ix_off" ] && note "not indexed (so INDEX and PER SNAP are -):${_ix_off} -- index one: $US index <LOCATION>"
	[ -n "$_ix_on" ] && note "indexed:${_ix_on} -- $US no-index <LOCATION> stops, rm-index <LOCATION> also deletes"

	## growth, only once the series says something
	printf '%s\n' "$_locs" | awk -F'\t' '{print $1}' | while IFS= read -r _th; do
		[ -n "$_th" ] || continue
		[ -n "$_only" ] && [ "$_th" != "$_only" ] && continue
		_tr=$(usage_trend "$_th") || continue
		[ -n "$_tr" ] || continue
		_per=$(printf '%s' "$_tr" | cut -f1)
		_free=$(printf '%s' "$_tr" | cut -f2)
		_days=$(printf '%s' "$_tr" | cut -f3)
		_span=$(printf '%s' "$_tr" | cut -f4)
		if [ "$_per" -gt 0 ] 2>/dev/null; then
			note "$_th grows $(human_bytes "$_per")/day over ${_span}d · $(human_bytes "$_free") free · full in ~${_days}d"
		else
			note "$_th is not growing over ${_span}d (thinning keeps up) · $(human_bytes "$_free") free"
		fi
	done
	return 0
}

#############################################################################
## ls
#############################################################################

## Print TAB-separated rows as columns sized to their WIDEST cell. Fixed printf
## widths were guessed from ordinary values, so one outlier -- 1011.5M, 433.9k,
## 202.8x! -- pushed every column after it out of line, on exactly the row
## that deserved attention. SPEC holds one letter per column: l or r.
table_align() {
	## Widths are counted in CHARACTERS. This awk counts bytes, in every
	## locale, so a cell holding a footnote mark "¹" (2 bytes) or a path with
	## an umlaut was padded short and pushed its row out of line. A UTF-8
	## continuation byte (0x80-0xBF) takes no column of its own, so it is not
	## counted -- and the padding is written by hand, since printf's %-Ns
	## would count bytes again.
	LC_ALL=C awk -F'\t' -v spec="$1" '
		function dw(s,    t) { t = s; return length(s) - gsub(/[\200-\277]/, "", t) }
		function sp(k,    p) { p = ""; while (k-- > 0) p = p " "; return p }
		{
			n[NR] = NF
			for (i = 1; i <= NF; i++) {
				c[NR, i] = $i
				if (dw($i) > w[i]) w[i] = dw($i)
			}
		}
		END {
			for (r = 1; r <= NR; r++) {
				line = ""
				for (i = 1; i <= n[r]; i++) {
					fill = sp(w[i] - dw(c[r, i]))
					if (substr(spec, i, 1) == "r") cell = fill c[r, i]
					else if (i == n[r]) cell = c[r, i]
					else cell = c[r, i] fill
					line = line (i > 1 ? "  " : "") cell
				}
				print line
			}
		}'
}

## the typical ADDED of a location, as a median over its snapshot rows
added_median() {
	printf '%s\n' "$1" | awk -F'\t' '$7 != "-" && $7 != "" {print $7}' | sort -n |
		awk '{v[NR] = $1} END {
			if (NR == 0) { print 0 }
			else if (NR % 2) { printf "%d\n", v[(NR + 1) / 2] }
			else { printf "%d\n", (v[NR / 2] + v[NR / 2 + 1]) / 2 }
		}'
}

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

## the machine-readable form of the snapshot table -- this is what a remote
## my-tm answers with, so nothing has to re-parse a human table over ssh.
json_ls() {
	_locs="$1"
	printf '[\n'
	_first=1
	while IFS= read -r _h; do
		[ -n "$_h" ] || continue
		_cached=false
		loc_ready "$_h" 2>/dev/null || _cached=true
		## --cached opens NOTHING, in JSON as on a terminal: this is the form a
		## status on another Mac asks for (my-tm -J --cached ls <path>), and
		## reading it live there attached a sparsebundle for minutes -- the very
		## wait --cached exists to prevent
		if [ "${OPT_CACHED:-0}" = "1" ]; then
			_cached=true
			_rows=$(snapshots_cached_only "$_h")
		elif loc_read_without_opening "$_h"; then
			## the same answer for the same reason, without being asked: a
			## store named by PATH is never opened by a read
			_cached=true
			_rows=$(snapshots_cached_only "$_h")
		else
			_rows=$(snapshots_get "$_h")
		fi
		[ -n "$_rows" ] || continue
		_covs=$(index_covered_list "$_h")
		_prog=$(index_in_progress "$_h") || _prog=""
		_nowts="${_prog%% *}"
		printf '%s\n' "$_rows" | sort -t"$(printf '\t')" -k3,3nr |
		while IFS="$(printf '\t')" read -r _l _ts _ep _id _xid _f _a _t2 _u _st _vol; do
			[ -n "${_ts:-}" ] || continue
			[ "$_first" = "1" ] && _first=0 || printf ',\n'
			printf '  {"location": "%s", "snapshot": "%s", "id": "%s", "epoch": %s,' \
				"$(json_escape "$_l")" "$_ts" "$_id" "${_ep:-0}"
			printf ' "files": "%s", "added": "%s", "total": "%s",' \
				"${_f:--}" "${_a:--}" "${_t2:--}"
			case "$_covs" in *" $_ts "*) _ix="yes" ;; *) _ix="no" ;; esac
			[ -n "$_nowts" ] && [ "$_ts" = "$_nowts" ] && _ix="now"
			printf ' "state": "%s", "volume": "%s", "indexed": "%s", "from_cache": %s}' \
				"${_st:-ok}" "$(json_escape "${_vol:--}")" "$_ix" "$_cached"
		done
	done <<_EOF
$_locs
_EOF
	printf '\n]\n'
	return 0
}

cmd_ls() {
	_only="${1:-}"
	if [ -n "$_only" ]; then
		_only=$(loc_resolve "$_only" adhoc) || err "$(no_such_location "$1")"
		_locs="$_only"
	else
		_locs=$(locations_all | awk -F'\t' '{print $1}')
	fi
	if [ "$JSON" = "1" ]; then
		json_ls "$_locs"
		return 0
	fi
	_now=$(now_epoch)
	while IFS= read -r _h; do
		[ -n "$_h" ] || continue
		_detached=0; _cached_only=0; _bypath=0
		if [ "$OPT_CACHED" = "1" ]; then
			## asked for what is already known, and nothing more: nothing is
			## mounted, attached or scanned. This is what a status on ANOTHER
			## Mac asks, so its "instant" is not paid for in minutes here.
			_rows=$(snapshots_cached_only "$_h")
			_cached_only=1
		elif loc_read_without_opening "$_h"; then
			_rows=$(snapshots_cached_only "$_h")
			_bypath=1
		elif loc_ready "$_h"; then
			_rows=$(snapshots_get "$_h")
		else
			## the disk is away: the last known table is still worth showing
			_rows=$(snapshots_cached_only "$_h")
			_detached=1
		fi
		if [ -z "$_rows" ]; then
			## asked about ONE location and there is nothing to show: say why.
			## Printing nothing reads like "no backups exist", which may be the
			## opposite of the truth -- the disk may simply be detached.
			if [ -n "$_only" ]; then
				if [ "$_cached_only" = "1" ]; then
					note "$_h: nothing has been read from it yet -- $US ls $_h opens it once"
				elif [ "$_bypath" = "1" ]; then
					note "$_h: not attached, and nothing is remembered about it -- a store named by PATH is never opened by a read. To open it: $US refresh $(loc_target "$_h")"
				elif [ "$_detached" = "1" ]; then
					note "$_h is not attached, and nothing is remembered about it yet -- attach it, then: $US refresh $_h"
				else
					note "$_h has no snapshots"
				fi
			fi
			continue
		fi
		[ -z "$_only" ] && printf '\n%s:\n' "$_h"
		[ "$_detached" = "1" ] &&
			note "$_h is not attached -- this is the last known table"
		[ "$_cached_only" = "1" ] &&
			note "$_h: the last known table (--cached opens nothing)"
		[ "$_bypath" = "1" ] &&
			note "$_h is not attached -- the last known table (a store named by PATH is never opened by a read)"

		_max="${LIMIT:-20}"
		[ "$OPT_ALL" = "1" ] && _max=0
		_total=$(printf '%s\n' "$_rows" | count_lines)
		## the MEDIAN, not the mean: a handful of huge backups (a VM image, a
		## restored archive) drag a mean up until every ordinary night reads
		## 0.0x and a real spike no longer stands out.
		_avg=$(added_median "$_rows")

		## per snapshot: covered by the index, being walked right now, or not
		_covs=$(index_covered_list "$_h")
		_prog=$(index_in_progress "$_h") || _prog=""
		_nowts="${_prog%% *}"
		_ncov=$(printf '%s\n' "$_rows" | awk -F'\t' -v c="$_covs" 'NF && index(c, " " $2 " ") {n++} END {print n+0}')
		{
		printf 'ID\tSNAPSHOT\tAGE\tFILES\tADDED\tDRIFT\tTOTAL\tINDEXED\tVOL\n'
		printf '%s\n' "$_rows" | sort -t"$(printf '\t')" -k3,3nr |
		{
			_i=0
			while IFS="$(printf '\t')" read -r _l _ts _ep _id _xid _files _added _total2 _uniq _state _vol; do
				_i=$(( _i + 1 ))
				[ "$_max" -gt 0 ] && [ "$_i" -gt "$_max" ] && break
				_age=$(human_age $(( _now - ${_ep:-0} )))
				_drift="-"
				if [ "${_added:-}" != "-" ] && [ "$_avg" -gt 0 ]; then
					_drift=$(awk -v a="$_added" -v m="$_avg" -v f="$HEALTH_DRIFT_FACTOR" \
						'BEGIN {r = a / m; printf "%.1fx%s\n", r, (r >= f ? "!" : " ")}')
				fi
				_st=""
				[ "${_state:-ok}" != "ok" ] && _st=" [$_state]"
				case "$_covs" in
					*" $_ts "*) _ix="yes" ;;
					*) _ix="no" ;;
				esac
				[ -n "$_nowts" ] && [ "$_ts" = "$_nowts" ] && _ix="now"
				printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s%s\n' \
					"$_id" "$(ts_display "$_ts")" "$_age" \
					"$(human_count "$_files")" "$(human_bytes "$_added")" "$_drift" \
					"$(human_bytes "$_total2")" "$_ix" \
					"${_vol:--}" "$_st"
			done
		}
		} | table_align "llrrrrrll"
		## local snapshots carry no manifest, so there is no ADDED to average:
		## saying "median 0" would state a measurement that was never made
		_med=""
		[ "$_avg" -gt 0 ] && _med=" · ADDED median $(human_bytes "$_avg")"
		_ixn=" · indexed $_ncov/$_total"
		[ -n "$_nowts" ] && _ixn="$_ixn, walking $(ts_display "$_nowts") now"
		if [ "$_max" -gt 0 ] && [ "$_total" -gt "$_max" ]; then
			note "$(( _total - _max )) more (--all)$_med$_ixn"
		else
			note "$_total snapshots$_med$_ixn"
		fi
	done <<_EOF
$_locs
_EOF
	return 0
}

#############################################################################
## lookup
##   Covered snapshots come from the version store with no mount at all.  The
##   rest are mounted, stat'ed in ONE exec for all of them, released, and filed.
#############################################################################

## which locations back up the volume a path lives on
locs_covering_path() {
	_p="$1"
	if [ -n "$SRC" ]; then printf '%s\n' "$SRC"; return 0; fi
	if [ "$OPT_ALL" = "1" ]; then
		locations_all | awk -F'\t' '{print $1}'
		return 0
	fi
	## nearest existing ancestor identifies the volume even for a deleted file
	_a="$_p"
	while [ ! -e "$_a" ] && [ "$_a" != "/" ]; do _a=$(dirname "$_a"); done
	_uuid=$(path_volume_uuid "$_a")
	_any=0
	_locs=$(locations_all | awk -F'\t' '{print $1}')
	while IFS= read -r _h; do
		[ -n "$_h" ] || continue
		loc_ready "$_h" || continue
		loc_is_remote "$_h" && continue
		if [ "$(loc_kind "$_h")" = "local" ]; then
			[ "$_uuid" = "$(path_volume_uuid /System/Volumes/Data)" ] &&
				{ printf '%s\n' "$_h"; _any=1; }
			continue
		fi
		## A store that is open can say exactly which volumes it holds. One that is
		## away cannot, and assuming it does NOT cover the path would answer "no
		## backups" about a disk we simply cannot see -- so it stays in the list.
		_su=$(loc_source_uuids "$_h" 2>/dev/null) || _su=""
		if [ -n "$_su" ] && [ -n "$_uuid" ]; then
			if printf '%s\n' "$_su" | grep -qxF "$_uuid"; then
				printf '%s\n' "$_h"; _any=1
			fi
			continue
		fi
		printf '%s\n' "$_h"; _any=1
	done <<_EOF
$_locs
_EOF
	[ "$_any" = "1" ] || locations_all | awk -F'\t' '$2 != "local" {print $1}'
	return 0
}

## the path as it appears inside a snapshot's volume dir
path_in_volume() {
	_p="$1"
	case "$_p" in
		/System/Volumes/Data/*) printf '%s\n' "${_p#/System/Volumes/Data}" ;;
		*) printf '%s\n' "$_p" ;;
	esac
}

## Collapse consecutive snapshots holding the SAME version into one row.
##
## The key is size+mtime, deliberately NOT the inode. Time Machine does not
## keep an inode stable across snapshots of every store: measured on a
## network sparsebundle, a file untouched since 2020 had a different inode
## in all 100 snapshots, which reported 100 "distinct versions" of a file
## that never changed. Size+mtime is right in both cases.
lookup_collapse() {
	awk -F'\t' '
		{
			key = $5 "|" $6;
			if (NR > 1 && key == prev) next;
			prev = key;
			print $0;
		}
	'
}

## stat one chunk of mounted snapshots in a single exec, file the facts, and
## release that chunk again.  <workdir> <location> <relative path>
lookup_flush() {
	_w="$1"; _loc="$2"; _relp="$3"
	if [ -s "$_w/paths" ]; then
		## NUL-separated into one stat: a path inside a backup can contain
		## spaces, so word-splitting an argument list would corrupt it
		cut -f4 "$_w/paths" | tr '\n' '\0' |
			xargs -0 stat -f '%N%t%i %z %m' >"$_w/stats" 2>"$_w/staterr" || true
		## A failed stat is NOT "absent". It was once taken as that, and stored
		## for good: two runs at once, one reading inside the other's mount,
		## recorded a file that was plainly there as gone. Absent is only "no
		## such file" in a volume that is still there and readable; anything
		## else -- permission, a mount released underneath -- is not an answer.
		: >"$_w/roots"
		cut -f5 "$_w/paths" | sort -u >"$_w/roots.all"
		while IFS= read -r _r; do
			[ -n "$_r" ] && [ -d "$_r" ] && [ -x "$_r" ] && printf '%s\n' "$_r" >>"$_w/roots"
		done <"$_w/roots.all"
		: >"$_w/unread"
		## "stat: <path>: No such file or directory" -- macOS 26 repeats the
		## "stat: " before the reason, so only the start and the end are fixed
		awk -F'\t' -v unread="$_w/unread" '
			function missing(pre,    i) {
				for (i = 1; i <= ne; i++)
					if (index(err[i], pre) == 1 && err[i] ~ /No such file or directory$/) return 1
				return 0
			}
			FILENAME ~ /stats$/   { st[$1] = $2; next }
			FILENAME ~ /staterr$/ { err[++ne] = $0; next }
			FILENAME ~ /roots$/   { ok[$0] = 1; next }
			FILENAME ~ /paths$/ {
				if ($4 in st) v = st[$4]
				else if (missing("stat: " $4 ": ") && ($5 in ok)) v = "- - -"
				else { print $1 "\t" $4 > unread; next }
				split(v, a, " ");
				printf "%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, $3, a[1], a[2], a[3];
			}
		' "$_w/stats" "$_w/staterr" "$_w/roots" "$_w/paths" >"$_w/chunk_known"
		while IFS="$(printf '\t')" read -r _ut _up; do
			[ -n "$_ut" ] || continue
			_ue=$(awk -v p="stat: $_up: " 'index($0, p) == 1 {r = substr($0, length(p) + 1); sub(/^stat: /, "", r); print r; exit}' "$_w/staterr")
			warn "could not read it in $(ts_display "$_ut"): ${_ue:-its volume is no longer mounted}"
		done <"$_w/unread"
		cat "$_w/chunk_known" >>"$_w/known"
		## snapshots are immutable, so these rows are permanent facts
		awk -F'\t' -v p="$_relp" '{printf "%s\t%s\t%s\t%s\t%s\n", $1, p, $4, $5, $6}' \
			"$_w/chunk_known" | vs_put "$_loc"
	fi
	if [ -s "$_w/mnts" ]; then
		while IFS= read -r _m; do
			[ -n "$_m" ] || continue
			snap_umount "$_m" 0 >/dev/null 2>&1
		done <"$_w/mnts"
	fi
	: >"$_w/paths"; : >"$_w/mnts"
	return 0
}

## Split snapshot rows (stdin, as snapshots_get prints them) against a file of
## answers "<ts> TAB <inode> TAB <size> TAB <mtime>": the answered ones are
## appended to <known> as "ts ep id inode size mtime" -- and to <copy> too,
## unless it is "none" -- and the rest to <rest> unchanged, for the next source.
lookup_split() {                # <answers> <known> <rest> <copy>
	LC_ALL=C awk -F'\t' -v OFS='\t' -v known="$2" -v rest="$3" -v copy="$4" '
		FILENAME == ARGV[1] { if (!($1 in a)) a[$1] = $2 OFS $3 OFS $4; next }
		$2 == "" { next }
		$2 in a {
			print $2, $3, $4, a[$2] >>known
			if (copy != "none") print $2, $3, $4, a[$2] >>copy
			next
		}
		{ print >>rest }
	' "$1" -
}

cmd_lookup() {
	_p="$1"; _scope="${2:-}"
	case "$_p" in
		/*) : ;;
		*)  _p="$PWD/$_p" ;;
	esac
	_rel=$(path_in_volume "$_p")

	## the live file, for the =live / changed comparison
	_live=$(stat -f '%i %z %m' "$_p" 2>/dev/null || true)
	_live_i=$(printf '%s' "$_live" | awk '{print $1}')
	_live_s=$(printf '%s' "$_live" | awk '{print $2}')
	_live_m=$(printf '%s' "$_live" | awk '{print $3}')

	if [ -n "$_scope" ]; then _locs="$_scope"; else _locs=$(locs_covering_path "$_p"); fi

	_any=0
	while IFS= read -r _h; do
		[ -n "$_h" ] || continue
		_rows=$(snapshots_get "$_h")
		[ -n "$_rows" ] || continue
		_any=1

		_work=$(tmp_dir lk) || return 1
		: >"$_work/known"; : >"$_work/todo"; : >"$_work/pending"; : >"$_work/indexed"
		## 1. the answers already kept -- root's shared cache first, then this
		##    user's own -- in ONE pass, not a process per snapshot
		vs_check_generation
		for _vf in $(vs_current_files); do
			LC_ALL=C awk -F'\t' -v l="$_h" -v p="$_rel" \
				'$1 == l && $3 == p {print $2 "\t" $4 "\t" $5 "\t" $6}' "$_vf"
		done >"$_work/kept"
		printf '%s\n' "$_rows" | lookup_split "$_work/kept" "$_work/known" "$_work/pending" none
		## 2. what the index walk recorded, for the rest -- replaying its deltas
		##    costs seconds, so its answers are kept like any other, and the next
		##    run (root's, or any user's reading root's) does not replay them
		if [ -s "$_work/pending" ]; then
			vs_versions_for "$_h" "$_rel" 2>/dev/null |
				awk -F'\t' -v OFS='\t' '{print $1, "-", $2, $3}' >"$_work/indexed"
			if [ -s "$_work/indexed" ]; then
				dbg "lookup $_h: $(count_lines <"$_work/indexed") snapshots answered from the index"
				: >"$_work/unanswered"
				lookup_split "$_work/indexed" "$_work/known" "$_work/unanswered" "$_work/fromidx" <"$_work/pending"
				[ -s "$_work/fromidx" ] &&
					awk -F'\t' -v p="$_rel" '{printf "%s\t%s\t%s\t%s\t%s\n", $1, p, $4, $5, $6}' \
						"$_work/fromidx" | vs_put "$_h"
				mv -f "$_work/unanswered" "$_work/pending"
			fi
		fi
		## 3. the rest is read live: "ts ep id volume"
		awk -F'\t' -v OFS='\t' '$2 != "" { v = $11; if (v == "" || v == "-") v = "Data"; print $2, $3, $4, v }' \
			"$_work/pending" >"$_work/todo"
		_ntodo=$(count_lines < "$_work/todo")
		_nknown=$(count_lines < "$_work/known")
		dbg "lookup $_h: $_nknown from the version store, $_ntodo to read live"

		if [ "$_ntodo" -gt 0 ]; then
			[ "$_ntodo" -gt "$LOOKUP_CHUNK" ] &&
				msg "reading $_ntodo of $(( _ntodo + _nknown )) snapshots of '$_h' -- $_nknown already known from the index and earlier lookups; these are kept once read"
			## In chunks: mount up to LOOKUP_CHUNK snapshots, stat them all in ONE
			## exec, release them, next chunk.  Mounting the whole history at once
			## would pin every snapshot against Time Machine's thinning for as long
			## as the run lasts, and releasing them again is not free.
			: >"$_work/paths"; : >"$_work/mnts"; _inchunk=0
			while IFS="$(printf '\t')" read -r _ts _ep _id _vol; do
				[ -n "${_ts:-}" ] || continue
				_mp=$(transient_snapshot "$_h" "$_ts") || continue
				printf '%s\n' "$_mp" >>"$_work/mnts"
				_vr=$(mnt_volume_path "$_h" "$_ts" "$_vol")
				printf '%s\t%s\t%s\t%s\t%s\n' "$_ts" "$_ep" "$_id" "$_vr$_rel" "$_vr" >>"$_work/paths"
				_inchunk=$(( _inchunk + 1 ))
				if [ "$_inchunk" -ge "$LOOKUP_CHUNK" ]; then
					lookup_flush "$_work" "$_h" "$_rel"
					_inchunk=0
				fi
			done <"$_work/todo"
			lookup_flush "$_work" "$_h" "$_rel"
			## could-not-read is NOT the same answer as not-there
			_got=$(count_lines < "$_work/known")
			_missed=$(( _nknown + _ntodo - _got ))
			if [ "$_missed" -gt 0 ]; then
				warn "$_missed of $_ntodo snapshots could not be read (see the errors above) -- that is not the same as the file being absent from them"
			fi
		fi

		## collapse identical versions (inode+size+mtime), newest row per group
		printf '%-8s %-20s %5s %6s  %s\n' ID SNAPSHOT AGE SIZE STATE
		_now=$(now_epoch)
		sort -t"$(printf '\t')" -k2,2nr "$_work/known" | lookup_collapse >"$_work/distinct"

		_ndist=0
		while IFS="$(printf '\t')" read -r _ts _ep _id _i _s _m; do
			[ -n "${_ts:-}" ] || continue
			_ndist=$(( _ndist + 1 ))
			## Presence is decided by SIZE, never by the inode. The version store
			## records path, size and mtime -- there is no inode in it, so testing
			## one reported every indexed snapshot as "absent" whatever it held.
			## Identity is size+mtime everywhere else here too, because an inode is
			## not stable across snapshots of every store (see the collapse in §6).
			if [ "${_s:--}" = "-" ]; then
				_state="absent"; _size="-"
			elif [ "$_s" = "${_live_s:-x}" ] && [ "$_m" = "${_live_m:-x}" ]; then
				_state="=live"; _size=$(human_bytes "$_s")
			else
				_state="changed"; _size=$(human_bytes "$_s")
			fi
			printf '%-8s %-20s %5s %6s  %s\n' \
				"$_id" "$(ts_display "$_ts")" "$(human_age $(( _now - _ep )))" "$_size" "$_state"
		done <"$_work/distinct"

		_tot=$(printf '%s\n' "$_rows" | count_lines)
		note "$_h · $_ndist distinct versions in $_tot snapshots"
		rm -rf "$_work"
	done <<_EOF
$_locs
_EOF
	[ "$_any" = "1" ] || note "no location backs up $_p (--all to search every location)"
	return 0
}

#############################################################################
## find
#############################################################################

cmd_find() {
	_glob="$1"; _scope="${2:-}"
	if [ -n "$_scope" ] && printf '%s' "$_scope" | grep -q '^[0-9a-z]'; then
		if _hit=$(resolve_id "$_scope" 2>/dev/null) && [ -n "$_hit" ]; then
			cmd_find_in_snapshot "$_hit" "$_glob"
			return $?
		fi
	fi
	if [ -n "$_scope" ]; then _locs="$_scope"; else _locs=$(locations_all | awk -F'\t' '{print $1}'); fi

	_pattern="$_glob"
	case "$_pattern" in
		*[*?[]*) : ;;
		*) _pattern="*$_pattern*" ;;
	esac

	_hits=$(tmp_file find) || return 1
	_noidx=""
	while IFS= read -r _h; do
		[ -n "$_h" ] || continue
		_dbs=$(index_dbs "$_h")
		## nothing to search in here -- remembered, so the answer can say so
		## instead of reading as "no such file was ever backed up"
		[ -n "$_dbs" ] || { _noidx="$_noidx $_h"; continue; }
		run_echo locate -d "$_dbs" "$_pattern"
		locate -d "$_dbs" "$_pattern" 2>/dev/null | sed -e 's|^.*\.backup/[^/]*||' |
			grep '^/' >>"$_hits" 2>/dev/null || true
	done <<_EOF
$_locs
_EOF

	_n=$(sort -u "$_hits" | count_lines)
	if [ "$_n" -eq 0 ]; then
		rm -f "$_hits"
		## "no match" is only true of what was searched: a store with no index
		## was not searched at all, and saying "no match" about it is a lie
		if [ -n "$_noidx" ]; then
			note "not indexed here, so not searched:${_noidx} -- index one: $US index <LOCATION>"
			return 0
		fi
		_l=$(printf '%s\n' "$_locs" | head -n 1)
		_cov=$(index_covered_count "$_l")
		_tot=$(snapshots_get "$_l" 2>/dev/null | count_lines)
		note "no match · index covers $_cov/$_tot snapshots ($US index $_l)"
		return 0
	fi

	printf '%-48s %8s  %-10s  %s\n' PATH VERSIONS NEWEST OLDEST
	_max="${LIMIT:-20}"
	[ "$OPT_ALL" = "1" ] && _max=0
	_i=0
	sort -u "$_hits" | while IFS= read -r _p; do
		_i=$(( _i + 1 ))
		[ "$_max" -gt 0 ] && [ "$_i" -gt "$_max" ] && break
		_vers="?"; _new="-"; _old="-"
		_vrows=$(for _f in $(vs_current_files); do
			awk -F'\t' -v p="$_p" '$3 == p && $4 != "-" {print $2}' "$_f"
		done | sort -u)
		if [ -n "$_vrows" ]; then
			_vers=$(printf '%s\n' "$_vrows" | count_lines)
			_new=$(printf '%s\n' "$_vrows" | tail -n 1 | cut -c1-10)
			_old=$(printf '%s\n' "$_vrows" | head -n 1 | cut -c1-10)
		fi
		printf '%-48s %8s  %-10s  %s\n' "$(printf '%s' "$_p" | cut -c1-48)" "$_vers" "$_new" "$_old"
	done
	[ "$_max" -gt 0 ] && [ "$_n" -gt "$_max" ] &&
		note "$(( _n - _max )) more (--all) · $US <path> for the version table"
	## the hits are only from what WAS searched -- say what was not
	[ -n "$_noidx" ] &&
		note "not indexed here, so not searched:${_noidx} -- index one: $US index <LOCATION>"
	rm -f "$_hits"
	return 0
}

## find <ID> <GLOB>: a live walk of one snapshot, no index involved
cmd_find_in_snapshot() {
	_hit="$1"; _glob="$2"
	_loc=$(printf '%s' "$_hit" | awk -F'\t' '{print $1}')
	_ts=$(printf '%s' "$_hit" | awk -F'\t' '{print $2}')
	_vol=$(snapshots_get "$_loc" | awk -F'\t' -v t="$_ts" '$2 == t {print $11; exit}')
	[ "${_vol:--}" = "-" ] && _vol="Data"
	_mp=$(transient_snapshot "$_loc" "$_ts") || err "could not mount $_ts"
	_base=$(mnt_volume_path "$_loc" "$_ts" "$_vol")
	msg "walking $(ts_display "$_ts") live (no index needed, and slow)"
	run_traced find "$_base" -name "$_glob" 2>/dev/null | sed "s|^$_base||"
	cleanup_transient
	return 0
}

#############################################################################
## show
#############################################################################

cmd_show() {
	_hit=$(resolve_id "$1") || snapshot_gone "$1"
	[ -n "$_hit" ] || snapshot_gone "$1"
	_loc=$(printf '%s' "$_hit" | awk -F'\t' '{print $1}')
	_ts=$(printf '%s' "$_hit" | awk -F'\t' '{print $2}')
	_id=$(printf '%s' "$_hit" | awk -F'\t' '{print $3}')
	_path="${2:-}"

	_row=$(snapshots_get "$_loc" | awk -F'\t' -v t="$_ts" '$2 == t')
	_ep=$(printf '%s' "$_row" | awk -F'\t' '{print $3}')
	_files=$(printf '%s' "$_row" | awk -F'\t' '{print $6}')
	_added=$(printf '%s' "$_row" | awk -F'\t' '{print $7}')
	_total=$(printf '%s' "$_row" | awk -F'\t' '{print $8}')
	_uniq=$(printf '%s' "$_row" | awk -F'\t' '{print $9}')
	_state=$(printf '%s' "$_row" | awk -F'\t' '{print $10}')
	_vol=$(printf '%s' "$_row" | awk -F'\t' '{print $11}')
	[ "${_vol:--}" = "-" ] && _vol="Data"

	if [ -z "$_path" ]; then
		printf '%-10s %s\n' ID "$_id"
		printf '%-10s %s\n' SNAPSHOT "$(ts_display "$_ts")"
		printf '%-10s %s\n' LOCATION "$_loc"
		printf '%-10s %s\n' AGE "$(human_age $(( $(now_epoch) - ${_ep:-0} )))"
		printf '%-10s %s\n' FILES "$(human_count "$_files")"
		printf '%-10s %s\n' ADDED "$(human_bytes "$_added")"
		printf '%-10s %s\n' TOTAL "$(human_bytes "$_total")"
		printf '%-10s %s\n' VOLUME "$_vol"
		printf '%-10s %s\n' STATE "${_state:-ok}"
		## only advertise the browsable path when it is really there: a tree
		## that refresh has never built is a path that does not exist
		_browse="$(tm_root)/$_loc/$_ts/$_vol"
		if [ -e "$_browse" ]; then
			printf '%-10s %s\n' BROWSE "$_browse"
		elif [ -L "$_browse" ] || [ -d "$(dirname "$_browse")" ]; then
			## the tree entry is there; it is simply not mounted yet
			printf '%-10s %s  (%s mount %s <TTL> to fill it)\n' \
				BROWSE "$_browse" "$US" "$_id"
		else
			_why=""
			( jobs_blind_on "$_loc" ) &&
				_why="; the jobs cannot see into network volumes -- JOBS_RUN_WITH_FULL_DISK_ACCESS=1 keeps it built"
			printf '%-10s %s  (%s refresh %s to build the tree%s)\n' \
				BROWSE "$_browse" "$US" "$_loc" "$_why"
		fi
		return 0
	fi

	_rel=$(path_in_volume "$(abs_path "$_path")")
	_mp=$(transient_snapshot "$_loc" "$_ts") || err "could not mount $_ts"
	_full="$(mnt_volume_path "$_loc" "$_ts" "$_vol")$_rel"
	if [ -e "$_full" ]; then
		_st=$(stat -f '%z%t%Sm%t%Sp %Su:%Sg' "$_full" 2>/dev/null)
		printf '%-10s %s\n' PATH "$_rel"
		printf '%-10s %s\n' IN "$_id ($(ts_display "$_ts"))"
		printf '%-10s %s\n' SIZE "$(human_bytes "$(printf '%s' "$_st" | cut -f1)")"
		printf '%-10s %s\n' MTIME "$(printf '%s' "$_st" | cut -f2)"
		printf '%-10s %s\n' MODE "$(printf '%s' "$_st" | cut -f3)"
		printf '%-10s %s\n' FULL "$_full"
	else
		note "$_rel: not in $_id ($(ts_display "$_ts"))"
	fi
	cleanup_transient
	return 0
}

abs_path() {
	case "$1" in
		/*) _ap="$1" ;;
		*)  _ap="$PWD/$1" ;;
	esac
	## "./my-tm.sh" would otherwise read back as "/some/dir/./my-tm.sh"
	printf '%s\n' "$_ap" | sed -e 's|/\./|/|g' -e 's|//*|/|g'
}

#############################################################################
## NOTIFICATIONS  (dependency-free by default; root reaches the GUI session)
#############################################################################

notify() {
	_title="my-tm"; _msg="$1"
	## The test suite's notifications go to its own log and never to a person.
	## Run without a terminal -- from an agent, from cron -- its health checks
	## are "headless", and its fake stores (a newest backup 652h old, on
	## purpose) sent a dozen real alerts that made no sense to the reader.
	## Exported by the suite, so the my-tm processes it starts obey it too.
	if [ -n "${MY_TM_NOTIFY_LOG:-}" ]; then
		printf '%s\n' "$_msg" >>"$MY_TM_NOTIFY_LOG" 2>/dev/null
		return 0
	fi
	if [ -n "$NOTIFY_CMD" ] && [ -x "$NOTIFY_CMD" ]; then
		"$NOTIFY_CMD" -- "$_msg" >/dev/null 2>&1 && return 0
		dbg "NOTIFY_CMD failed, falling back to osascript"
	elif [ -n "$NOTIFY_CMD" ]; then
		dbg "NOTIFY_CMD not executable ($NOTIFY_CMD), falling back to osascript"
	fi
	## strings go in as osascript ARGUMENTS: quotes and backslashes in a
	## message can then neither break the script nor inject into it.
	if is_root; then
		_cu=$(stat -f '%Su' /dev/console 2>/dev/null)
		[ -n "$_cu" ] && [ "$_cu" != "root" ] || return 0
		_uid=$(id -u "$_cu" 2>/dev/null) || return 0
		launchctl asuser "$_uid" sudo -u "$_cu" osascript \
			-e 'on run argv' \
			-e 'display notification (item 2 of argv) with title (item 1 of argv)' \
			-e 'end run' "$_title" "$_msg" >/dev/null 2>&1
	else
		osascript \
			-e 'on run argv' \
			-e 'display notification (item 2 of argv) with title (item 1 of argv)' \
			-e 'end run' "$_title" "$_msg" >/dev/null 2>&1
	fi
	return 0
}

#############################################################################
## mount / umount
#############################################################################

## the destination's configured backup interval, in seconds
backup_interval_of() {
	_h="$1"
	_v=$(defaults read /Library/Preferences/com.apple.TimeMachine AutoBackupInterval 2>/dev/null)
	case "${_v:-}" in
		[0-9]*) printf '%s\n' "$_v"; return 0 ;;
	esac
	## no preference readable -> use the observed spacing of recent snapshots
	snapshots_get "$_h" | sort -t"$(printf '\t')" -k3,3nr | head -n 6 |
		awk -F'\t' '{e[NR] = $3} END {
			if (NR < 2) { print 3600; exit }
			for (i = 1; i < NR; i++) { d = e[i] - e[i+1]; if (d > 0) { s += d; n++ } }
			if (n) printf "%d\n", s / n; else print 3600
		}'
	return 0
}

ttl_sanity_warn() {
	_h="$1"; _ttl="$2"
	_iv=$(backup_interval_of "$_h")
	[ -n "$_iv" ] && [ "$_iv" -gt 0 ] || return 0
	_ceiling=$(( _iv / 4 ))
	[ "$_ttl" -le "$_ceiling" ] && return 0
	_blocked=$(( _ttl / _iv ))
	[ "$_blocked" -lt 1 ] && _blocked=1
	_ivh=$(awk -v s="$_iv" 'BEGIN {
		if (s % 86400 == 0) printf "every %dd\n", s / 86400;
		else if (s % 3600 == 0) printf "%s\n", (s == 3600 ? "hourly" : sprintf("every %dh", s / 3600));
		else printf "every %dm\n", s / 60 }')
	_sane=$(awk -v c="$_ceiling" 'BEGIN {
		if (c >= 3600) printf "%dh\n", c / 3600; else printf "%dm\n", int(c / 60) }')
	warn "$(awk -v t="$_ttl" 'BEGIN {printf "%s", (t >= 3600 ? sprintf("%dh", t/3600) : sprintf("%dm", t/60))}') on '$_h' (backs up $_ivh) - thinning is blocked for ~$_blocked backups."
	printf '     A quarter of the interval is the sane ceiling here: %s. Continuing.\n' "$_sane" >&2
	[ "$NOTIFY_MOUNT_WARN" = "1" ] &&
		notify "mount on '$_h' outlives $_sane - thinning is blocked while it lasts"
	return 0
}

cmd_mount() {
	_what="${1:-}"; _ttl_s="${2:-}"; _where="${3:-}"
	[ -n "$_what" ] || err "mount needs <ID>|<LOCATION>|--all and a <TTL> (7m / 4h / 2d). See mount --help"
	[ -n "$_ttl_s" ] || err "mount needs a <TTL>: how long you need it (7m / 4h / 5h3m / 2d). It is asked for because a mounted snapshot cannot be deleted -- see mount --help"
	_ttl=$(parse_ttl "$_ttl_s") ||
		err "'$_ttl_s' is not a TTL. Use <N>m, <N>h or <N>d, combinable: 7m / 4h / 5h3m / 2d"
	[ -n "$_ttl" ] ||
		err "'$_ttl_s' is not a TTL. Use <N>m, <N>h or <N>d, combinable: 7m / 4h / 5h3m / 2d"

	## a location: its newest snapshot, or every one with --all
	if _h=$(loc_resolve "$_what" adhoc); then
		ttl_sanity_warn "$_h" "$_ttl"
		if [ "$OPT_ALL" = "1" ]; then
			_list=$(snapshots_get "$_h" | sort -t"$(printf '\t')" -k3,3n | awk -F'\t' '{print $2"\t"$11}')
		else
			_list=$(snapshots_get "$_h" | sort -t"$(printf '\t')" -k3,3nr | head -n 1 | awk -F'\t' '{print $2"\t"$11}')
		fi
		[ -n "$_list" ] || err "$_h: no snapshots"
		while IFS="$(printf '\t')" read -r _ts _vol; do
			[ -n "${_ts:-}" ] || continue
			[ "${_vol:--}" = "-" ] && _vol="Data"
			_mp=""
			if [ -n "$_where" ]; then
				_mp="$(abs_path "$_where")/$_ts"
				need_dir "$_mp"
			fi
			_got=$(snap_mount "$_h" "$_ts" "$_ttl" "" "$_mp") || continue
			## print where the files ACTUALLY are: a snapshot macOS already had
			## mounted is reused where it sits, not at our tree path
			snap_volume_root_at "$_got" "$_h" "$_ts" "$_vol"
		done <<_EOF
$_list
_EOF
		return 0
	fi

	_hit=$(resolve_id "$_what") || snapshot_gone "$_what"
	[ -n "$_hit" ] || snapshot_gone "$_what"
	_loc=$(printf '%s' "$_hit" | awk -F'\t' '{print $1}')
	_ts=$(printf '%s' "$_hit" | awk -F'\t' '{print $2}')
	_vol=$(snapshots_get "$_loc" | awk -F'\t' -v t="$_ts" '$2 == t {print $11; exit}')
	[ "${_vol:--}" = "-" ] && _vol="Data"
	ttl_sanity_warn "$_loc" "$_ttl"
	_mp=""
	[ -n "$_where" ] && { _mp=$(abs_path "$_where"); need_dir "$_mp"; }
	_got=$(snap_mount "$_loc" "$_ts" "$_ttl" "" "$_mp") || err "mount failed"
	snap_volume_root_at "$_got" "$_loc" "$_ts" "$_vol"
	return 0
}

cmd_umount() {
	_what="${1:-}"
	## take over anything attached that nothing is tracking, so it can be released
	images_adopt_orphans
	_records=$(mounts_read_all)
	[ -n "$_records" ] || { note "nothing mounted by $US"; return 0; }
	_tmp=$(tmp_file um) || return 1
	printf '%s\n' "$_records" >"$_tmp"
	_hitloc=""; _hitid=""
	if [ "$OPT_ALL" != "1" ] && [ -n "$_what" ]; then
		if _hl=$(loc_resolve "$_what" adhoc); then
			_hitloc="$_hl"
		else
			_h=$(resolve_id "$_what") || snapshot_gone "$_what"
			_hitid=$(printf '%s' "$_h" | awk -F'\t' '{print $3}')
		fi
	fi
	_n=0
	## one lsof for the whole set, not one per mount
	_busy=""
	[ "$FORCE" = "1" ] || _busy=$(awk -F'\t' '{print $3}' "$_tmp" | busy_mounts)
	while IFS="$(printf '\t')" read -r _id _loc _mp _made _ttl _pid _flags; do
		[ -n "${_mp:-}" ] || continue
		[ -n "$_hitloc" ] && [ "$_loc" != "$_hitloc" ] && continue
		[ -n "$_hitid" ] && [ "$_id" != "$_hitid" ] && continue
		if ! mount_table_has "$_mp"; then mount_record_drop "$_mp"; continue; fi
		if [ "$FORCE" != "1" ] && printf '%s\n' "$_busy" | grep -qxF "$_mp" 2>/dev/null; then
			warn "$_mp is busy:"
			lsof -n -P -- "$_mp" 2>/dev/null | head -n 5 >&2
			warn "still needed? leave it. Otherwise: $US umount -f $_what"
			continue
		fi
		case "${_flags:-}" in
			*image*)
				if image_detach "$_mp"; then
					mount_record_drop "$_mp"
					msg "detached $_mp"
					_n=$(( _n + 1 ))
				else
					warn "could not detach $_mp"
				fi
				continue
				;;
		esac
		if snap_umount "$_mp" "$FORCE"; then
			msg "released $_mp"
			_n=$(( _n + 1 ))
		else
			warn "could not release $_mp"
		fi
	done <"$_tmp"
	rm -f "$_tmp"
	note "$_n mount(s) released"
	return 0
}

#############################################################################
## open / cat / cp / diff
#############################################################################

## resolve <ID> <PATH> to a live filesystem path inside a transient mount
## echoes: loc <TAB> ts <TAB> id <TAB> fullpath <TAB> relpath
snapshot_file() {
	_hit=$(resolve_id "$1") || snapshot_gone "$1"
	[ -n "$_hit" ] || snapshot_gone "$1"
	_loc=$(printf '%s' "$_hit" | awk -F'\t' '{print $1}')
	_ts=$(printf '%s' "$_hit" | awk -F'\t' '{print $2}')
	_id=$(printf '%s' "$_hit" | awk -F'\t' '{print $3}')
	_rel=$(path_in_volume "$(abs_path "$2")")
	if loc_is_remote "$_loc"; then
		printf '%s\t%s\t%s\t\t%s\n' "$_loc" "$_ts" "$_id" "$_rel"
		return 0
	fi
	_vol=$(snapshots_get "$_loc" | awk -F'\t' -v t="$_ts" '$2 == t {print $11; exit}')
	[ "${_vol:--}" = "-" ] && _vol="Data"
	transient_snapshot "$_loc" "$_ts" >/dev/null || err "could not mount $(ts_display "$_ts")"
	printf '%s\t%s\t%s\t%s\t%s\n' "$_loc" "$_ts" "$_id" \
		"$(mnt_volume_path "$_loc" "$_ts" "$_vol")$_rel" "$_rel"
	return 0
}

cmd_cat() {
	_i=$(snapshot_file "$1" "$2")
	_loc=$(printf '%s' "$_i" | awk -F'\t' '{print $1}')
	_full=$(printf '%s' "$_i" | awk -F'\t' '{print $4}')
	_rel=$(printf '%s' "$_i" | awk -F'\t' '{print $5}')
	if loc_is_remote "$_loc"; then
		_t=$(loc_target "$_loc")
		_ts=$(printf '%s' "$_i" | awk -F'\t' '{print $2}')
		## TWO arguments: the remote's cat is <ID> <PATH>, and one string
		## with the two run together is neither. The path is the one inside the
		## volume, so the remote resolves it against its own mountpoint.
		remote_job "$_loc" cat "$_ts" "$_rel" && return 0
		err "remote cat failed"
	fi
	[ -f "$_full" ] || err "$_rel: not in that snapshot"
	run_traced cat "$_full"
	return 0
}

cmd_open() {
	_i=$(snapshot_file "$1" "$2")
	_full=$(printf '%s' "$_i" | awk -F'\t' '{print $4}')
	_rel=$(printf '%s' "$_i" | awk -F'\t' '{print $5}')
	_loc=$(printf '%s' "$_i" | awk -F'\t' '{print $1}')
	if loc_is_remote "$_loc"; then
		## The file keeps its OWN name inside that directory, so the
		## application still recognises it by extension.
		_od=$(tmp_kept_dir open) || err "cannot make a directory for the fetched file"
		_tmpf="$_od/$(basename "$_rel")"
		cmd_cat "$1" "$2" >"$_tmpf" || err "could not fetch the remote file"
		msg "fetched to $_tmpf -- it stays there, nothing cleans it up"
		run_traced open "$_tmpf"
		return 0
	fi
	[ -e "$_full" ] || err "$_rel: not in that snapshot"
	## a transient mount would be released the moment we return, so promote it
	_loc2=$(printf '%s' "$_i" | awk -F'\t' '{print $1}')
	_ts2=$(printf '%s' "$_i" | awk -F'\t' '{print $2}')
	rm -f "$TRANSIENT_LIST"
	snap_mount "$_loc2" "$_ts2" 1800 "" >/dev/null
	why "kept for 30 minutes so the application can still read it"
	run_traced open "$_full"
	return 0
}

cmd_cp() {
	_i=$(snapshot_file "$1" "$2")
	_full=$(printf '%s' "$_i" | awk -F'\t' '{print $4}')
	_rel=$(printf '%s' "$_i" | awk -F'\t' '{print $5}')
	_loc=$(printf '%s' "$_i" | awk -F'\t' '{print $1}')
	_dest="${3:-}"
	[ -n "$_dest" ] || _dest="$PWD/$(basename "$_rel")"
	[ -d "$_dest" ] && _dest="$_dest/$(basename "$_rel")"
	if [ -e "$_dest" ] && [ "$FORCE" != "1" ]; then
		err "$_dest exists. The live copy is the one you are worried about -- pass -f to overwrite."
	fi
	if loc_is_remote "$_loc"; then
		cmd_cat "$1" "$2" >"$_dest" || err "remote copy failed"
		msg "wrote $_dest"
		return 0
	fi
	[ -e "$_full" ] || err "$_rel: not in that snapshot"
	run_traced cp -p "$_full" "$_dest" || err "copy failed"
	msg "wrote $_dest"
	return 0
}

cmd_diff() {
	_hit=$(resolve_id "$1") || snapshot_gone "$1"
	_loc=$(printf '%s' "$_hit" | awk -F'\t' '{print $1}')
	_ts=$(printf '%s' "$_hit" | awk -F'\t' '{print $2}')
	_vol=$(snapshots_get "$_loc" | awk -F'\t' -v t="$_ts" '$2 == t {print $11; exit}')
	[ "${_vol:--}" = "-" ] && _vol="Data"
	_files=$(snapshots_get "$_loc" | awk -F'\t' -v t="$_ts" '$2 == t {print $6; exit}')
	transient_snapshot "$_loc" "$_ts" >/dev/null || err "could not mount $(ts_display "$_ts")"
	_base=$(mnt_volume_path "$_loc" "$_ts" "$_vol")

	if [ -n "${2:-}" ]; then
		_rel=$(path_in_volume "$(abs_path "$2")")
		run_traced diff -r "$_base$_rel" "$(abs_path "$2")"
		return 0
	fi
	if [ "${_files:--}" != "-" ]; then
		_eta=$(awk -v n="$_files" 'BEGIN {
			lo = n / 15000 / 60; hi = n / 8000 / 60;
			printf "roughly %d-%d min", (lo < 1 ? 1 : lo), (hi < 2 ? 2 : hi) }')
		note "$(human_count "$_files") files, $_eta. Ctrl-C is safe."
	fi
	run_traced tmutil compare "$_base" "/System/Volumes/Data"
	return 0
}

#############################################################################
## index
#############################################################################

cmd_index() {
	## check the toolchain BEFORE walking anything: discovering it is missing
	## after a twenty-minute walk would be a poor way to find out
	locate_tool locate.mklocatedb >/dev/null ||
		err "locate.mklocatedb not found (looked on PATH and in /usr/libexec). The name index find uses cannot be built without it."
	_targets="$*"
	_iw_all=""; [ "${OPT_ALL:-0}" = "1" ] && _iw_all=" --all"
	index_writable "index${_targets:+ $_targets}$_iw_all"
	## drop what has been thinned away since the last run, before adding more
	for _ph in $(locations_all | awk -F'\t' '$2 != "local" || 1 {print $1}'); do
		loc_reachable "$_ph" && vs_prune "$_ph"
	done
	_locs=""
	_snaps=""
	if [ -z "$_targets" ]; then
		## the opted-in ones only -- indexing is never something my-tm starts
		## doing to a location nobody asked it to
		for _t in $(locations_all | awk -F'\t' '$2 != "local" {print $1}'); do
			( loc_indexes "$_t" ) && _locs="$_locs $_t"
		done
		if [ -z "$_locs" ]; then
			note "nothing is indexed -- $US index <LOCATION> opts one in"
			return 0
		fi
	else
		for _t in $_targets; do
			if _tl=$(loc_resolve "$_t"); then
				_locs="$_locs $_tl"
			else
				_snaps="$_snaps $_t"
			fi
		done
		## Naming a location OPTS IT IN, so the daemons keep it current from now
		## on -- a change to the shared list, and root's to make. Only the ones
		## that are not opted in yet need that: re-indexing a location already on
		## the list writes nothing, so it must not demand root either.
		_optin=""
		for _t in $_locs; do
			( loc_indexes "$_t" ) || _optin="$_optin $_t"
		done
		if [ -n "$_optin" ]; then
			## built as " h1 h2", so it already reads as arguments
			locations_writable "index$_optin"
			for _t in $_optin; do
				loc_set_index "$_t" 1 &&
					msg "$_t: indexed from now on ($US no-index $_t stops it)"
			done
		fi
	fi

	if [ -n "$_snaps" ]; then
		for _s in $_snaps; do
			_hit=$(resolve_id "$_s") || snapshot_gone "$_s"
			index_one "$(printf '%s' "$_hit" | awk -F'\t' '{print $1}')" \
			          "$(printf '%s' "$_hit" | awk -F'\t' '{print $2}')"
		done
		index_consolidate_all "$_locs"
		return 0
	fi

	for _h in $_locs; do
		loc_reachable "$_h" || { warn "$_h: not reachable, skipped"; continue; }
		loc_is_remote "$_h" && { index_remote "$_h"; continue; }
		_rows=$(snapshots_get "$_h" | sort -t"$(printf '\t')" -k3,3n)
		[ -n "$_rows" ] || continue
		_list=""
		if [ "$OPT_ALL" = "1" ]; then
			_list=$(printf '%s\n' "$_rows" | awk -F'\t' '{print $2}')
			_n=$(printf '%s\n' "$_list" | count_lines)
			warn "$_h: walking all $_n snapshots. This is an overnight job, and Time Machine's thinning is blocked on the one snapshot being walked at a time. Ctrl-C is safe."
		else
			for _b in $INDEX_BASELINES; do
				case "$_b" in
					newest) _list="$_list
$(printf '%s\n' "$_rows" | tail -n 1 | awk -F'\t' '{print $2}')" ;;
					oldest) _list="$_list
$(printf '%s\n' "$_rows" | head -n 1 | awk -F'\t' '{print $2}')" ;;
				esac
			done
		fi
		_iw_n=0; _iw_ok=0; _iw_gone=0; _iw_fail=0; _iw_stop=0
		while IFS= read -r _ts; do
			[ -n "$_ts" ] || continue
			_iw_n=$((_iw_n + 1))
			## the baseline walk is two snapshots and the post-backup one
			## runs while the disk is deliberately still spinning: only the
			## hours-long --all walk steps aside for a running backup
			[ "$OPT_ALL" = "1" ] && index_wait_for_backup "$_h"
			index_one "$_h" "$_ts" && { _iw_ok=$((_iw_ok + 1)); continue; }
			case "$?" in
				3)  warn "$_h: stopping -- nothing here can be indexed until that is fixed"
				    _iw_stop=1; break ;;
				4)  _iw_gone=$((_iw_gone + 1)) ;;
				*)  _iw_fail=$((_iw_fail + 1)) ;;
			esac
		done <<_EOF
$_list
_EOF
		index_consolidate "$_h"
		index_walk_verdict "$_h" "$_iw_n" "$_iw_ok" "$_iw_gone" "$_iw_fail" "$_iw_stop"
	done
	return 0
}

## Stop indexing a location, keeping what it has. Separate from rm-index
## because the two answers to "stop" are different: an index that is no longer
## updated still answers find for the snapshots it covers.
cmd_no_index() {
	[ "$#" -ge 1 ] || err "no-index needs a <LOCATION>"
	_nxs=""
	for _nx in "$@"; do
		_nh=$(loc_resolve "$_nx") || err "$(no_such_location "$_nx")"
		_nxs="$_nxs $_nh"
	done
	locations_writable "no-index$_nxs"
	for _nx in $_nxs; do
		loc_set_index "$_nx" 0 || err "$_nx: could not write the location list"
		_nx_c=$(index_covered_count "$_nx")
		if [ "$_nx_c" -gt 0 ]; then
			msg "$_nx: no longer indexed -- the $_nx_c snapshot(s) it covers still answer $US find"
			why "$US rm-index $_nx deletes them too"
		else
			msg "$_nx: no longer indexed"
		fi
	done
	return 0
}

## Stop indexing a location AND delete what it has.
cmd_rm_index() {
	[ "$#" -ge 1 ] || err "rm-index needs a <LOCATION>"
	_rxs=""
	for _rx in "$@"; do
		_rh=$(loc_resolve "$_rx") || err "$(no_such_location "$_rx")"
		_rxs="$_rxs $_rh"
	done
	locations_writable "rm-index$_rxs"
	index_writable "rm-index$_rxs"
	for _rx in $_rxs; do
		_rx_c=$(index_covered_count "$_rx")
		loc_set_index "$_rx" 0 || err "$_rx: could not write the location list"
		_rx_n=$(index_rm "$_rx")
		msg "$_rx: index deleted [$_rx_n file(s), $_rx_c snapshot(s) covered] -- no longer indexed"
	done
	return 0
}

## What a finished walk is worth saying. The --all walk ANNOUNCES a plan
## ("walking all 57 snapshots"), so it owes a result: without one, a walk that
## reached 28 of 57 ended in exactly the same silence as one that reached all
## 57, and the only way to tell was to count the warnings by hand.
##
## Gone and unmountable are counted apart because they mean opposite things,
## and the FRACTION is not the signal -- the cause is. Snapshots thinned away
## while the walk ran are Time Machine working, at 5% or at 45%, so the line
## stays informational; a mount that really failed is something to fix at any
## count, so that one warns.
index_walk_verdict() {
	_wv_h="$1"; _wv_n="$2"; _wv_ok="$3"; _wv_gone="$4"; _wv_fail="$5"; _wv_stop="$6"
	[ "$_wv_n" -gt 0 ] || return 0
	## nothing to report on the quiet path: the baseline walk is two snapshots
	## after every backup, and it already said which it indexed
	[ "$OPT_ALL" = "1" ] || [ "$((_wv_gone + _wv_fail))" -gt 0 ] || return 0
	_wv_s="$_wv_h: indexed $_wv_ok of $_wv_n"
	[ "$_wv_gone" -gt 0 ] && _wv_s="$_wv_s · $_wv_gone gone before the walk reached them"
	[ "$_wv_fail" -gt 0 ] && _wv_s="$_wv_s · $_wv_fail could not be mounted"
	[ "$_wv_stop" = "1" ] && _wv_s="$_wv_s · stopped early"
	if [ "$_wv_fail" -gt 0 ] || [ "$_wv_stop" = "1" ]; then
		warn "$_wv_s"
	else
		msg "$_wv_s"
	fi
	[ "$_wv_gone" -gt 0 ] && minor "normal on a live Time Machine disk -- it thins as it goes, and the newest hourlies go first: $US index $_wv_h --all again picks up what is still there"
	return 0
}

## walk ONE snapshot: path list -> locate db, plus its exclusive size.
## Exactly one snapshot is pinned at a time, and it is released before the next.
index_one() {
	_h="$1"; _ts="$2"
	if unique_cache_dump "$_h" | awk -F'\t' -v t="$_ts" '$1 == t {found = 1} END {exit(found ? 0 : 1)}'; then
		dbg "index: $_ts already covered"
		return 0
	fi
	_vol=$(snapshots_get "$_h" | awk -F'\t' -v t="$_ts" '$2 == t {print $11; exit}')
	[ "${_vol:--}" = "-" ] && _vol="Data"

	_id=$(snap_id "$(loc_uuid "$_h")" "$_ts")
	_mp=$(mnt_point_for "$_h" "$_ts")
	msg "indexing $(ts_display "$_ts") of '$_h'"
	## The status is captured in the statement right after the call, not read
	## inside an `|| { ... }`: in that block any command put above the return --
	## a warn is the obvious one -- overwrites $? with its own 0, and then every
	## failed mount is handed back as a walked snapshot.
	snap_mount "$_h" "$_ts" 86400 "indexer" >/dev/null
	_io_rc="$?"
	if [ "$_io_rc" != "0" ]; then
		## Handed up unflattened, because each code is a different verdict and
		## only the caller can act on it: 3 is about the LOCATION (the grant is
		## missing, or the disk is gone), so the next snapshot cannot go
		## better; 4 is this snapshot gone since the list was read, which a
		## walk counts apart from a mount that really failed.
		##
		## And no second warning here. snap_mount has already named the cause;
		## restating it as "mount failed" printed two lines for one event, the
		## second one wrong -- a snapshot thinned away never failed to mount --
		## and with a raw timestamp beside the first line's display form, so
		## the pair did not even read as the same snapshot.
		return "$_io_rc"
	fi
	why "held only while this one snapshot is walked, and exempt from the sweep meanwhile"

	_base=$(mnt_volume_path "$_h" "$_ts" "$_vol")
	_dir=$(index_dir)
	need_dir "$_dir" || { snap_umount "$_mp"; return 1; }

	_paths=$(tmp_file idx) || { snap_umount "$_mp"; return 1; }
	## One walk, stats included: path + size + mtime for every entry, batched
	## through xargs so it is one stat exec per batch and not one per file. The
	## stats are what makes "which versions of this file do I have" answerable
	## later without mounting anything.
	run_echo find "$_base" -print0 \| xargs -0 stat -f '%N%t%z%t%m'
	_stats=$(tmp_file stat) || { snap_umount "$_mp"; return 1; }
	_walkrc=$(tmp_file walkrc) || { snap_umount "$_mp"; return 1; }
	## the same locale discipline for the walk itself. find's OWN status is
	## kept (dash has no pipefail): the pipeline's status is sort's, and sort
	## succeeds just as well on the half a list a disk pulled mid-walk leaves.
	{ find "$_base" -print0 2>/dev/null; echo $? >"$_walkrc"; } |
		xargs -0 stat -f '%N%t%z%t%m' 2>/dev/null |
		LC_ALL=C sed "s|^$_base||" |
		LC_ALL=C awk -F'\t' 'length($1) > 0' |
		LC_ALL=C sort >"$_stats"
	_count=$(count_lines < "$_stats")

	## NOTHING below may run on a partial walk: the version store would record
	## a delta that is missing paths, and index_mark_covered would close this
	## snapshot for good -- find would answer from half of it, for ever.
	## Leaving it unindexed costs one more walk; the next run resumes here.
	_wrc=$(cat "$_walkrc" 2>/dev/null); rm -f "$_walkrc"
	_gone=0
	loc_reachable "$_h" || _gone=1
	_why=""
	[ "$_gone" = "1" ] && _why="'$_h' is no longer reachable"
	[ -z "$_why" ] && [ "${_wrc:-1}" != "0" ] && _why="find exited ${_wrc:-?}"
	if [ -n "$_why" ]; then
		warn "$_ts: the walk did not finish ($_why) -- the snapshot stays unindexed, so the next index walks it again"
		rm -f "$_stats" "$_paths"
		snap_umount "$_mp" >/dev/null 2>&1
		## the disk being gone is not this snapshot's problem: 3 stops the walk
		[ "$_gone" = "1" ] && return 3
		return 1
	fi

	## No exclusive size here: macOS does not expose one for an APFS Time
	## Machine snapshot (tmutil uniquesize refuses with pathInAPFSBackup, and
	## diskutil reports no per-snapshot space), so asking cost a second full
	## walk of the disk to fail every time.
	## The version store first: its delta is what the name index needs.
	_vs_rc=0
	vs_record_snapshot "$_h" "$_ts" "$_stats" || _vs_rc=1

	## Only what this snapshot ADDS to the union goes into its increment: every
	## path it holds is either a real row of its delta or already in the indexed
	## snapshot before it, and find asks the union. A full list per snapshot
	## was ~57 MB each. The baseline has no delta, so its list is whole.
	_dlt="$(vs_dir "$_h")/d.$_ts.tsv.gz"
	if [ "$_vs_rc" = 0 ] && [ -f "$_dlt" ]; then
		gzip -cd <"$_dlt" 2>/dev/null | LC_ALL=C awk -F'\t' '$2 != "-" {print $1}' >"$_paths"
	else
		LC_ALL=C cut -f1 "$_stats" >"$_paths"
	fi
	_new=$(count_lines < "$_paths")
	dbg "index: $_new of $_count paths are new to the name index"
	if [ "$_new" -gt 0 ]; then
		if _mk=$(locate_tool locate.mklocatedb); then
			_inc=$(index_claim_increment "$_dir" "$_h") || {
				warn "$_ts: no increment name left for '$_h' -- consolidate first"
				rm -f "$_paths" "$_stats"
				snap_umount "$_mp" >/dev/null 2>&1
				return 1
			}
			if ! "$_mk" <"$_paths" >"$_inc" 2>/dev/null || [ ! -s "$_inc" ]; then
				warn "$_ts: building the name index failed -- nothing was written"
				rm -f "$_inc"
			fi
		else
			warn "locate.mklocatedb not found (looked on PATH and in /usr/libexec) -- the name index cannot be built"
			rm -f "$_paths" "$_stats"
			snap_umount "$_mp" >/dev/null 2>&1
			return 1
		fi
	fi

	index_mark_covered "$_h" "$_ts"
	msg "$(human_count "$_count") paths indexed"
	rm -f "$_stats"
	rm -f "$_paths"
	snap_umount "$_mp" >/dev/null 2>&1
	return 0
}

## fold the increments into one database when there are too many of them
index_consolidate() {
	_h="$1"
	_dir=$(index_dir)
	_incs=0
	for _f in "$_dir/$_h".inc.*.db; do
		[ -f "$_f" ] && _incs=$(( _incs + 1 ))
	done
	[ "$_incs" -ge "$INDEX_INC_MAX" ] || { dbg "index: $_incs increments, no consolidation yet"; return 0; }
	msg "consolidating $_incs index increments for '$_h'"
	why "one sort -u now, in a run that already took a while, instead of at an arbitrary later moment"
	_mk=$(locate_tool locate.mklocatedb) || {
		warn "locate.mklocatedb not found -- leaving the increments as they are"
		return 1
	}
	_all=$(tmp_file cons) || return 1
	for _f in "$_dir/$_h.db" "$_dir/$_h".inc.*.db; do
		[ -f "$_f" ] || continue
		locate -d "$_f" '*' 2>/dev/null >>"$_all"
	done
	LC_ALL=C sort -u "$_all" | "$_mk" >"$_dir/$_h.db.new" 2>/dev/null &&
		mv -f "$_dir/$_h.db.new" "$_dir/$_h.db" &&
		rm -f "$_dir/$_h".inc.*.db
	rm -f "$_all" "$_dir/$_h.db.new"
	return 0
}

index_consolidate_all() {
	for _h in $1; do index_consolidate "$_h"; done
	return 0
}

index_remote() {
	_h="$1"
	_t=$(loc_target "$_h")
	_rhost=$(remote_host "$_t")
	msg "indexing '$_h' on $_rhost (the walk stays where the disk is)"
	remote_job "$_h" index "$(remote_path "$_t")" || return 1
	if [ "${SHADOW_SSH_INDEX_FILES:-1}" = "1" ]; then
		_dir=$(index_dir); need_dir "$_dir"
		run_traced scp_batch "$_rhost:$CACHE_DIR/index/*.db" "$_dir/" 2>/dev/null ||
			dbg "no index database on $_rhost to shadow yet"
	fi
	return 0
}

## Run ONE my-tm command on the host that stores this location, and give back
## what it printed. The disk is there, so the reading and the indexing happen
## there too; only results cross the network.
##
## ssh locations are supported ONLY where my-tm is installed -- the copy
## `--install <host>` found or put there, whose directory locations.tsv
## records. That host's my-tm reads that host's own config; nothing is shipped
## from here, and nothing is ever run from a temporary copy.
## Every ssh and scp my-tm starts takes its options from HERE, and nowhere
## else -- the probe once had BatchMode while the command call beside it did
## not, and the difference only showed as a hang.
##
## ControlMaster=no on all of them: may USE a shared connection, never BECOMES
## one. With "ControlMaster auto" in an ssh config and no ControlPersist, the
## first ssh to a host becomes the master and stays in the foreground, and a
## master cannot exit while another session rides on it -- a status waited ten
## minutes for the user to log out of an unrelated ssh to ada.
##
## ClearAllForwardings on all of them: the port forwards in an ssh config
## (ada's has VNC on 5900 and a SOCKS port) are for the user's own logins. A
## tool's connection must neither take those ports while it runs nor print
## "bind [127.0.0.1]:5900: Address already in use" because the user's session
## already has them.
##
## Unattended calls (a probe, a question, a command that sends nothing) also
## never prompt, give up on a host that does not answer, and never read the
## terminal. Attended ones (--install, --uninstall) may ask: the reader is there.
##
## And they are BOUNDED: ConnectTimeout bounds the connection, SSH_RUN_TIMEOUT
## the run. The two are not the same failure -- a my-tm that looped on ada held
## a perfectly healthy connection while a status on horse waited with it, for
## as long as it was left alone. A watchdog rather than a poll, so a call that
## answers at once pays nothing for it; work with no honest bound (an index
## walk is hours) sets SSH_RUN_TIMEOUT=0 where it is called.
ssh_batch() {                   # <host> <command...>
	ssh_bounded "${SSH_RUN_TIMEOUT:-10m}" "$@"
}
## <bound> is how long the command may RUN: an interval, or 0 for no bound.
ssh_bounded() {                 # <bound> <host> <command...>
	_sb_max=$(parse_interval "$1") || _sb_max=600
	shift
	ssh -n -o BatchMode=yes -o ConnectTimeout="${SSH_CONNECT_TIMEOUT:-3}" \
		-o ControlMaster=no -o ClearAllForwardings=yes "$@" &
	_sb_pid=$!
	_sb_dog=""
	if [ "$_sb_max" -gt 0 ]; then
		## with its own descriptors: a watchdog holding the caller's pipe open
		## would be the hang it exists to prevent
		( sleep "$_sb_max"; kill "$_sb_pid" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
		_sb_dog=$!
	fi
	wait "$_sb_pid"; _sb_rc=$?
	if [ -n "$_sb_dog" ]; then
		kill "$_sb_dog" 2>/dev/null; wait "$_sb_dog" 2>/dev/null
		## 143 is SIGTERM, and the only TERM sent here is the watchdog's: ssh
		## reports a remote failure as 255 and a remote signal as 255 too,
		## never as a signal of its own
		if [ "$_sb_rc" = "143" ]; then
			warn "$1 did not answer in $(human_secs "$_sb_max") -- gave up (SSH_RUN_TIMEOUT)"
			return 1
		fi
	fi
	return "$_sb_rc"
}
scp_batch() {
	scp -o BatchMode=yes -o ConnectTimeout="${SSH_CONNECT_TIMEOUT:-3}" \
		-o ControlMaster=no -o ClearAllForwardings=yes "$@"
}
ssh_attended() { ssh -o ControlMaster=no -o ClearAllForwardings=yes "$@"; }
scp_attended() { scp -o ControlMaster=no -o ClearAllForwardings=yes "$@"; }

remote_run() {                  # <handle> <args...>
	remote_cmd "${SSH_RUN_TIMEOUT:-10m}" "$@"
}
## ...and the same with no run bound, for work that takes as long as it takes:
## a walk of every snapshot on the far side is hours, a file coming over the
## wire is as big as it is, and the near side cannot tell slow from stuck.
remote_job() {                  # <handle> <args...>
	remote_cmd 0 "$@"
}
remote_cmd() {                  # <bound> <handle> <args...>
	_rr_b="$1"; _rr_h="$2"; shift 2
	_rr_t=$(loc_target "$_rr_h")
	_rr_host=$(remote_host "$_rr_t")
	_rr_dir=$(loc_install_dir "$_rr_h")
	[ -n "$_rr_dir" ] ||
		err "my-tm is not installed on $_rr_host -- run: $US --install $_rr_host"
	# shellcheck disable=SC2029  # building the remote command line here is the point
	ssh_bounded "$_rr_b" "$_rr_host" "$_rr_dir/my-tm $*"
}

## Why the last read of this location's host failed, if it did -- written by
## the read, so a status that gets no table can say which of the two it is.
remote_read_err_file() { printf '%s/remote-err.%s\n' "$RUN_DIR" "$(slug "$1")"; }
remote_read_err() { cat "$(remote_read_err_file "$1")" 2>/dev/null; }

remote_snap_names() {
	_t=$(loc_target "$1")
	_rsn_host=$(remote_host "$_t")
	_rsn_out=$(tmp_file rsn) || return 1
	## What the remote says about ITS work belongs on this screen: attaching a
	## sparsebundle there takes minutes, and swallowing its progress made that
	## a silent hang here. Its lines are re-prefixed and named for the host, so
	## it is never in doubt which machine is talking.
	## A status asks for what the far side already knows, and nothing more: its
	## own rule is to never open a store for a status line, and asking a remote
	## to ls would make it open one there -- a status on horse once waited
	## 2m46s for ada to attach a sparsebundle. --cached comes BEFORE ls, so a
	## remote too old to know it refuses the call rather than opening anyway.
	_rsn_c=""
	[ "${STATUS_READ:-0}" = "1" ] && _rsn_c="--cached"
	## A read that FAILED is not a store nobody has read yet, and saying so
	## sent the reader to "ls it once" while the truth was that my-tm was no
	## longer at the recorded path there. The status is kept, and the first
	## thing the far side complained about, for whoever asks next.
	## in $RUN_DIR, not a variable: the caller reads the table in a command
	## substitution, and a subshell's variables never reach it
	rm -f "$(remote_read_err_file "$1")"
	_rsn_rc="$_rsn_out.rc"; _rsn_err="$_rsn_out.err"
	{ remote_run "$1" -J $_rsn_c ls "$(remote_path "$_t")" 2>&1 >"$_rsn_out"
	  printf '%s\n' "$?" >"$_rsn_rc"
	} | LC_ALL=C awk -v h="$_rsn_host" -v raw="$_rsn_err" '{
			line = $0; sub(/^[[:space:]]*(>>>|>>|~~~|-->|!!!|>|~)[[:space:]]?/, "", line)
			if (line == "") next
			print line >>raw
			if ($0 ~ /^[[:space:]]*!!!/) printf " !!! %s: %s\n", h, line
			else printf "    > %s: %s\n", h, line
		}' >&2
	if [ "$(cat "$_rsn_rc" 2>/dev/null)" != "0" ]; then
		_rsn_why=$(head -n 1 "$_rsn_err" 2>/dev/null)
		[ -n "$_rsn_why" ] || _rsn_why="it answered with an error"
		printf '%s\n' "$_rsn_why" >"$(remote_read_err_file "$1")" 2>/dev/null
		dbg "remote read of '$1' failed: $_rsn_why"
	fi
	rm -f "$_rsn_rc" "$_rsn_err"
	## the remote copy of my-tm answers in JSON, so nothing has to be re-parsed
	sed -nE 's/.*"snapshot": *"([0-9-]+)".*/\1/p' "$_rsn_out" | sort
	rm -f "$_rsn_out"
	return 0
}

#############################################################################
## verify
#############################################################################

cmd_verify() {
	_hit=$(resolve_id "$1") || snapshot_gone "$1"
	shift
	_loc=$(printf '%s' "$_hit" | awk -F'\t' '{print $1}')
	_ts=$(printf '%s' "$_hit" | awk -F'\t' '{print $2}')
	_vol=$(snapshots_get "$_loc" | awk -F'\t' -v t="$_ts" '$2 == t {print $11; exit}')
	[ "${_vol:--}" = "-" ] && _vol="Data"
	transient_snapshot "$_loc" "$_ts" >/dev/null || err "could not mount"
	_base=$(mnt_volume_path "$_loc" "$_ts" "$_vol")
	## tmutil verifychecksums says NOTHING when everything is fine, which is
	## indistinguishable from "the check never ran". Report the outcome.
	_probs=0; _checked=0
	if [ "$#" -eq 0 ]; then
		note "verifying the whole snapshot is slow; a directory or one file is quick"
		set -- "$_base"
		_whole=1
	else
		_whole=0
	fi
	for _p in "$@"; do
		if [ "$_whole" = "1" ]; then _t="$_p"; else
			_t="$_base$(path_in_volume "$(abs_path "$_p")")"
		fi
		if [ ! -e "$_t" ]; then
			warn "not in that snapshot: $_p"
			continue
		fi
		_checked=$(( _checked + 1 ))
		run_echo tmutil verifychecksums "$_t"
		_out=$(tmutil verifychecksums "$_t" 2>&1)
		if [ -n "$_out" ]; then
			printf '%s\n' "$_out"
			_n=$(printf '%s\n' "$_out" | count_lines)
			_probs=$(( _probs + _n ))
		fi
	done
	if [ "$_checked" -eq 0 ]; then
		note "nothing was checked"
	elif [ "$_probs" -eq 0 ]; then
		note "$_checked path(s) verified against the checksums stored at backup time: no problems"
	else
		note "$_probs problem(s) reported -- ! is a mismatch, ? an unusable stored checksum"
	fi
	[ "$_probs" -eq 0 ]
}

#############################################################################
## filesystem snapshot
#############################################################################

cmd_fs_snap() {
	run_traced tmutil localsnapshot || err "could not take a local snapshot"
	why "an APFS snapshot: metadata only, and PURGEABLE -- macOS deletes it under pressure"
	return 0
}

fs_snap_trim() {
	_names=$(tmutil listlocalsnapshots /System/Volumes/Data 2>/dev/null |
		sed -nE 's/^com\.apple\.TimeMachine\.([0-9-]+)\.local$/\1/p' | sort)
	[ -n "$_names" ] || return 0
	_n=$(printf '%s\n' "$_names" | count_lines)
	_now=$(now_epoch)
	_cut=$(( _now - FS_SNAP_KEEP_H * 3600 ))
	_drop=""
	while IFS= read -r _ts; do
		[ -n "$_ts" ] || continue
		_e=$(ts_to_epoch "$_ts")
		[ -n "$_e" ] || continue
		[ "$_e" -lt "$_cut" ] && _drop="$_drop $_ts"
	done <<_EOF
$_names
_EOF
	_over=$(( _n - FS_SNAP_MAX ))
	if [ "$_over" -gt 0 ]; then
		_extra=$(printf '%s\n' "$_names" | head -n "$_over")
		_drop="$_drop $_extra"
	fi
	for _ts in $_drop; do
		msg "thinning local snapshot $_ts (oldest first, mine and macOS's alike)"
		run_traced tmutil deletelocalsnapshots "$_ts" >/dev/null 2>&1
	done
	return 0
}

#############################################################################
## health
#############################################################################

HEALTH_RC=0
## what a headless run has to put in a notification: how many problems, and the
## first of each kind verbatim -- a count alone says nothing actionable
HEALTH_PROBLEMS=0
HEALTH_FIRST_FAIL=""
HEALTH_FIRST_WARN=""
health_say() {
	_lvl="$1"; shift
	case "$_lvl" in
		fail) printf ' !!! %s\n' "$*"; [ "$HEALTH_RC" -lt 2 ] && HEALTH_RC=2
		      HEALTH_PROBLEMS=$(( HEALTH_PROBLEMS + 1 ))
		      [ -n "$HEALTH_FIRST_FAIL" ] || HEALTH_FIRST_FAIL="$*" ;;
		warn) printf '  >> %s\n' "$*"; [ "$HEALTH_RC" -lt 1 ] && HEALTH_RC=1
		      HEALTH_PROBLEMS=$(( HEALTH_PROBLEMS + 1 ))
		      [ -n "$HEALTH_FIRST_WARN" ] || HEALTH_FIRST_WARN="$*" ;;
		hint) printf '  >> %s\n' "$*" ;;
		*)    printf '    > %s\n' "$*" ;;
	esac
	return 0
}

## Is anyone reading this run's output? A LaunchDaemon's stdout is a log file,
## so what it finds reaches a person only as a notification; a terminal has
## already shown it. A function, so the suite can say which case it is testing
## -- and deliberately NOT BACKGROUND_JOB, which cmd_health sets on itself.
health_is_headless() {
	[ -t 1 ] && return 1
	return 0
}

## " (+3 more: my-tm health)" when the run found more than the one problem
## being named. A count alone told the reader there was more and not where it
## was: a notification cannot be scrolled, so it names the command that lists
## every one of them.
health_more() {
	_hm=$(( HEALTH_PROBLEMS - 1 ))
	[ "$_hm" -gt 0 ] && printf ' (+%s more: %s health)' "$_hm" "$US"
	return 0
}

## A silent failure is what health exists to catch, so a run whose output
## nobody will read says it where a person will see it. The first problem goes
## in VERBATIM: "1 problem" is not something anyone can act on.
health_notify_headless() {
	health_is_headless || return 0
	if [ "$HEALTH_RC" -ge 2 ]; then
		notify "health: $HEALTH_FIRST_FAIL$(health_more)"
	elif [ "$HEALTH_RC" = "1" ] && [ "${HEADLESS_NOTIFY_HEALTH_WARNINGS:-1}" = "1" ]; then
		notify "health: $HEALTH_FIRST_WARN$(health_more)"
	fi
	return 0
}

## Which locations a health run covers. LOCAL used to be a synonym for ALL,
## so a daemon run here reached across the network on every single run.
health_locations() {
	case "${HEALTH_LOCATIONS:-}" in
		ALL) locations_all | awk -F'\t' '{print $1}' ;;
		ON-THIS-DISK) printf 'local\n' ;;
		LOCAL|"")
			## everything STORED on this Mac -- the boot volume's own snapshots,
			## an attached disk, a sparsebundle on one -- but not another host's
			## store, which that host checks for itself
			for _hl in $(locations_all | awk -F'\t' '{print $1}'); do
				[ "$(loc_kind "$_hl")" = "ssh" ] && continue
				printf '%s\n' "$_hl"
			done ;;
		*) printf '%s\n' "$HEALTH_LOCATIONS" | tr ' ' '\n' ;;
	esac
	return 0
}

cmd_health() {
	BACKGROUND_JOB=1
	HEALTH_PROBLEMS=0; HEALTH_FIRST_FAIL=""; HEALTH_FIRST_WARN=""
	_only="${1:-}"
	if [ -n "$_only" ]; then
		_locs=$(loc_resolve "$_only" adhoc) || err "$(no_such_location "$_only")"
	else
		_locs=$(health_locations)
	fi
	_now=$(now_epoch)

	while IFS= read -r _h; do
		[ -n "$_h" ] || continue
		loc_line "$_h" >/dev/null 2>&1 || continue
		## A destination my-tm itself put to sleep is not "not reachable" --
		## it is exactly where it was left. Answer from the cache instead of
		## spinning it up, and say so, because a cached age is a fact about
		## the last time anyone looked.
		_asleep=0; _bypath=0
		if ! loc_reachable "$_h"; then
			if loc_is_quiet "$_h"; then
				_asleep=1
				dbg "$_h is quiet and asleep -- answering from the cache"
			else
				health_say fail "$_h: destination not reachable"
				continue
			fi
		fi
		_t=$(loc_target "$_h")
		if [ "$_asleep" = "1" ]; then
			_rows=$(snapshots_cached_only "$_h")
		elif loc_read_without_opening "$_h"; then
			_rows=$(snapshots_cached_only "$_h")
			_bypath=1
		else
			_rows=$(snapshots_get "$_h")
		fi
		if [ -z "$_rows" ]; then
			## "no snapshots found" would be a verdict about the STORE; what
			## happened is that nothing here may open it, which is a fact about
			## this run -- a warning, never a failure of the backup
			if [ "$_bypath" = "1" ]; then
				health_say warn "$_h: not attached, and nothing is remembered about it -- a store named by PATH is never opened by a read, so its state is unknown here"
			else
				health_say fail "$_h: no snapshots found"
			fi
			continue
		fi
		_from=""
		[ "$_asleep" = "1" ] && _from=" [cached; disk asleep]"
		[ "$_bypath" = "1" ] && _from=" [cached; not attached]"
		_lastep=$(printf '%s\n' "$_rows" | sort -t"$(printf '\t')" -k3,3n | tail -n 1 | awk -F'\t' '{print $3}')
		_agh=$(( (_now - _lastep) / 3600 ))
		## the age this location's newest backup should stay under; 0 = none. A
		## number without a unit is refused: parse_interval would read 48 as seconds
		_hma=$(loc_param "$_h" HEALTH_MAX_AGE)
		_hmas=""
		case "$_hma" in *[smhd]) _hmas=$(parse_interval "$_hma") || _hmas="" ;; esac
		if [ "$_hma" = "0" ]; then
			health_say ok "$_h: newest backup ${_agh}h old$_from [no age expected: HEALTH_MAX_AGE=0]"
		elif [ -z "$_hmas" ]; then
			health_say warn "$_h: HEALTH_MAX_AGE is '$_hma' -- give it a unit (48h, 2d), or 0 for no age expected"
		elif [ $(( _now - _lastep )) -gt "$_hmas" ]; then
			health_say fail "$_h: newest backup is ${_agh}h old (limit $_hma)$_from -- Time Machine fails silently, this is the one to watch"
		else
			health_say ok "$_h: newest backup ${_agh}h old$_from"
		fi

		if [ "$_t" != "local" ] && [ -d "$_t" ]; then
			_free=$(vol_free_pct "$_t")
			if [ -n "$_free" ] && [ "$_free" -lt "$HEALTH_MIN_FREE_PCT" ]; then
				health_say fail "$_h: ${_free}% free (limit ${HEALTH_MIN_FREE_PCT}%)"
			else
				health_say ok "$_h: ${_free}% free"
			fi
		fi

		_bad=$(printf '%s\n' "$_rows" | awk -F'\t' '$10 == "inprogress" || $10 == "interrupted"' | count_lines)
		[ "$_bad" -gt "$HEALTH_MAX_INTERRUPTED" ] &&
			health_say fail "$_h: $_bad interrupted/in-progress leftovers (limit $HEALTH_MAX_INTERRUPTED)"

		_avg=$(added_median "$_rows")
		if [ "$_avg" -gt 0 ]; then
			_spike=$(printf '%s\n' "$_rows" | sort -t"$(printf '\t')" -k3,3nr | head -n 1 |
				awk -F'\t' -v m="$_avg" -v f="$HEALTH_DRIFT_FACTOR" \
					'$7 != "-" && $7 >= m * f {printf "%.1f\n", $7 / m}')
			[ -n "$_spike" ] &&
				health_say warn "$_h: last backup wrote ${_spike}x the average -- something big got swept in ($US --setup to exclude it)"
		fi
	done <<_EOF
$_locs
_EOF

	## local snapshots present at all?
	_lsn=$(tmutil listlocalsnapshots /System/Volumes/Data 2>/dev/null | count_match 'com.apple')
	[ "$_lsn" -eq 0 ] &&
		health_say warn "no local APFS snapshots -- the only history that works with no backup disk attached"
	## and the other way round: they live ON the boot volume, so a pile that
	## never gets trimmed is a startup disk filling up
	[ "$_lsn" -gt "$(( ${FS_SNAP_MAX:-48} * 2 ))" ] &&
		health_say warn "$_lsn local APFS snapshots on / (FS_SNAP_MAX $FS_SNAP_MAX) -- they take space on the boot volume ($US fs-snap trims to the cap)"

	## paths that MUST be backed up
	if [ -n "$HEALTH_WATCH_PATHS" ]; then
		while IFS= read -r _p; do
			[ -n "$_p" ] || continue
			[ -e "$_p" ] || { health_say warn "watched path does not exist: $_p"; continue; }
			if tmutil isexcluded "$_p" 2>/dev/null | grep -q '\[Excluded\]'; then
				health_say fail "watched path is EXCLUDED from backup: $_p"
			else
				health_say ok "watched path is covered: $_p"
			fi
		done <<_EOF
$HEALTH_WATCH_PATHS
_EOF
	fi

	## a mount that outlived its TTL and could not be released
	_stale=$(mounts_read_all | awk -F'\t' -v now="$_now" '$4 + $5 < now' | count_lines)
	[ "$_stale" -gt 0 ] &&
		health_say warn "$_stale mount(s) past their TTL -- a mounted snapshot blocks thinning ($US umount --all)"

	## checksums, only for the paths the user named
	if [ -n "$HEALTH_VERIFY" ]; then
		_newest=$(snapshots_all | sort -t"$(printf '\t')" -k3,3nr | head -n 1)
		if [ -n "$_newest" ]; then
			_l=$(printf '%s' "$_newest" | awk -F'\t' '{print $1}')
			_ts=$(printf '%s' "$_newest" | awk -F'\t' '{print $2}')
			_vol=$(printf '%s' "$_newest" | awk -F'\t' '{print $11}')
			[ "${_vol:--}" = "-" ] && _vol="Data"
			transient_snapshot "$_l" "$_ts" >/dev/null && {
				_base=$(mnt_volume_path "$_l" "$_ts" "$_vol")
				while IFS= read -r _p; do
					[ -n "$_p" ] || continue
					if tmutil verifychecksums "$_base$(path_in_volume "$_p")" >/dev/null 2>&1; then
						health_say ok "checksums verified: $_p"
					else
						health_say fail "checksum problem under $_p"
					fi
				done <<_EOF
$HEALTH_VERIFY
_EOF
				cleanup_transient
			}
		fi
	fi

	## Full Disk Access -- one pointer, not a stack of errors from each command
	## that would have needed it
	if ! has_full_disk_access; then
		if [ "${JOBS_RUN_WITH_FULL_DISK_ACCESS:-0}" = "1" ]; then
			health_say warn "no Full Disk Access: rm, verify and Time Machine's own listings will fail. Grant it in System Settings > Privacy & Security > Full Disk Access -- to your terminal, or for the jobs to $JOBS_LAUNCHER"
		else
			health_say warn "no Full Disk Access: rm, verify and Time Machine's own listings will fail. Grant it in System Settings > Privacy & Security > Full Disk Access, to the program that runs my-tm (your terminal, or the job binary)"
		fi
	else
		health_say ok "Full Disk Access is granted"
	fi

	## the job access setting -- a line only where it changed what the jobs
	## could do today
	for _gh in $(locations_all | awk -F'\t' '{print $1}'); do
		( jobs_blind_on "$_gh" ) &&
			health_say hint "$_gh is on a network volume, but the jobs lack Full Disk Access to see inside -- JOBS_RUN_WITH_FULL_DISK_ACCESS=1"
	done
	if [ -n "$HEALTH_VERIFY" ] && [ "${JOBS_RUN_WITH_FULL_DISK_ACCESS:-0}" != "1" ] && ! has_full_disk_access; then
		health_say hint "HEALTH_VERIFY needs Full Disk Access in the jobs -- JOBS_RUN_WITH_FULL_DISK_ACCESS=1"
	fi
	_lufh=$(locations_user_file) && health_say warn "$_lufh is no longer read -- locations are shared now ($US status lists what to add again as root)"

	## my-tm's own tree, which --install excludes
	if ! tmutil isexcluded "$CACHE_DIR" 2>/dev/null | grep -q '\[Excluded\]'; then
		health_say warn "$CACHE_DIR is NOT excluded from Time Machine -- it holds mounted snapshots and caches my-tm rebuilds: tmutil addexclusion -p $CACHE_DIR"
	fi

	## the jobs we installed
	for _j in "$MAINT_JOB" "$HEALTH_JOB" $(backup_jobs_all); do
		_pl="$JOBS_DIR/$_j.plist"
		[ -f "$_pl" ] || continue
		_prog=$(plutil -extract ProgramArguments.0 raw -o - "$_pl" 2>/dev/null)
		[ -n "$_prog" ] && [ ! -x "$_prog" ] &&
			health_say fail "job $_j points at a path that is not executable: $_prog"
	done

	case "$HEALTH_RC" in
		0) note "all checks passed" ;;
		1) note "warnings above" ;;
		*) note "FAILURES above" ;;
	esac

	health_notify_headless
	return "$HEALTH_RC"
}

#############################################################################
## rm   (snapshots; forgetting a location is forget)
#############################################################################

## Deleting a snapshot happens where the store is. `tmutil delete` run HERE
## with a host:/path would address a local path that does not exist -- or, far
## worse, one that does. Refuse, and name the command to run on the host.
refuse_remote_delete() {        # <handle> <what>
	loc_is_remote "$1" || return 1
	_rd_t=$(loc_target "$1")
	err "$1 is on $(remote_host "$_rd_t") -- $2 deletes where the store is: ssh $(remote_host "$_rd_t") my-tm $2 ..."
}

cmd_rm() {
	_go=0; _ids=""
	for _a in "$@"; do
		case "$_a" in
			go) _go=1 ;;
			*)  _ids="$_ids $_a" ;;
		esac
	done
	[ -n "$_ids" ] || err "rm needs one or more <ID> and the literal word go"

	_plan=$(tmp_file rm) || return 1
	for _w in $_ids; do
		_hit=$(resolve_id "$_w") || { warn "$_w: no such snapshot"; continue; }
		[ -n "$_hit" ] || { warn "$_w: no such snapshot"; continue; }
		_loc=$(printf '%s' "$_hit" | awk -F'\t' '{print $1}')
		_ts=$(printf '%s' "$_hit" | awk -F'\t' '{print $2}')
		_id=$(printf '%s' "$_hit" | awk -F'\t' '{print $3}')
		refuse_remote_delete "$_loc" rm
		## The cache is an index, never the authority for a destructive call, so
		## the store itself is asked. But "I cannot see the store" is NOT "the
		## snapshot is gone": saying so about a detached disk would report a
		## deletion that never happened.
		if ! loc_reachable "$_loc"; then
			warn "$_id: cannot verify against '$_loc' -- it is not attached, so nothing here can be deleted. Attach it and run this again."
			continue
		fi
		if ! snap_names "$_loc" | grep -qx "$_ts"; then
			note "$_id ($(ts_display "$_ts")): already deleted"
			continue
		fi
		_u=$(unique_cache_dump "$_loc" | awk -F'\t' -v t="$_ts" '$1 == t {print $2; exit}')
		printf '%s\t%s\t%s\t%s\n' "$_loc" "$_ts" "$_id" "${_u:--}" >>"$_plan"
	done

	if [ ! -s "$_plan" ]; then
		rm -f "$_plan"
		return 0
	fi
	printf '%-8s %-20s %-10s %s\n' ID SNAPSHOT LOCATION FREES
	_sum=0
	while IFS="$(printf '\t')" read -r _loc _ts _id _u; do
		printf '%-8s %-20s %-10s %s\n' "$_id" "$(ts_display "$_ts")" "$_loc" \
			"$(size_or_q "${_u:--}")"
		case "${_u:--}" in [0-9]*) _sum=$(( _sum + _u )) ;; esac
	done <"$_plan"
	note "frees about $(human_bytes "$_sum") · there is NO trash for this: an APFS snapshot's blocks go immediately"

	if [ "$_go" != "1" ]; then
		## show the exact command line, so a dry run is reviewable as such
		while IFS="$(printf '\t')" read -r _loc _ts _id _u; do
			if [ "$(loc_target "$_loc")" = "local" ]; then
				minor "would run: tmutil deletelocalsnapshots $_ts"
			else
				minor "would run: tmutil delete -d $(loc_target "$_loc") -t $_ts"
			fi
		done <"$_plan"
		note "dry run. Add the literal word 'go' to do it."
		rm -f "$_plan"
		return 0
	fi

	## root is needed for any backup-store snapshot; check once, before anything
	if awk -F'\t' '{print $1}' "$_plan" | while IFS= read -r _l; do
		[ "$(loc_target "$_l")" = "local" ] || { printf 'need\n'; break; }
	done | grep -q need; then
		require_root "deleting a backup snapshot"
	fi

	_rm_locs=""
	while IFS="$(printf '\t')" read -r _loc _ts _id _u; do
		_rm_locs="$_rm_locs $_loc"
		if [ "$(loc_target "$_loc")" = "local" ]; then
			run_traced tmutil deletelocalsnapshots "$_ts" || warn "$_id: delete failed"
		else
			run_traced tmutil delete -d "$(loc_store_path "$_loc")" -t "$_ts" || warn "$_id: delete failed"
		fi
	done <"$_plan"
	rm -f "$_plan"
	## drop the table of each store deleted from, and nothing else: the cache
	## also holds the last known table of every disk that is away
	for _rm_h in $(printf '%s' "$_rm_locs" | tr ' ' '\n' | sort -u); do
		snapshots_cache_drop "$_rm_h"
	done
	return 0
}

snapshots_cache_invalidate() {
	_cf=$(snapshots_cache_file)
	[ -f "$_cf" ] && rm -f "$_cf"
	return 0
}

## Forget ONE location's rows. Every other location keeps its last known
## table -- for a disk that is away, the only one there is until it is back.
snapshots_cache_drop() {
	_scd_cf=$(snapshots_cache_file)
	[ -f "$_scd_cf" ] || return 0
	## read it all before writing: the writer replaces the very file being read,
	## and a cache that cannot be read is left alone rather than emptied
	_scd_all=$(cache_read_checked "$_scd_cf" 2>/dev/null) || return 0
	_scd_keep=$(printf '%s\n' "$_scd_all" | awk -F'\t' -v l="$1" 'NF && $1 != l')
	{ [ -z "$_scd_keep" ] || printf '%s\n' "$_scd_keep"; } |
		cache_write_checked "$_scd_cf" 2>/dev/null || dbg "snapshots cache not writable: $_scd_cf"
	return 0
}

#############################################################################
## thin   (selection only; the deleting is rm's job)
#############################################################################

## policy -> keep/del decision per snapshot.
## Spans are counted backwards from now and are cumulative: "24h:hourly 7d:daily"
## means hourly inside the last 24h, then daily out to 7 days.  Anything older
## than the last span is KEPT unless the policy ends in a `*:` rule.
thin_select() {
	_policy="$1"; _now="$2"
	awk -F'\t' -v policy="$_policy" -v now="$_now" '
		function bucket(gran, ts, ep) {
			if (gran == "hourly")    return substr(ts, 1, 13);
			if (gran == "daily")     return substr(ts, 1, 10);
			if (gran == "weekly")    return int(ep / 604800);
			if (gran == "monthly")   return substr(ts, 1, 7);
			if (gran == "quarterly") return substr(ts, 1, 4) "Q" int((substr(ts, 6, 2) - 1) / 3);
			if (gran == "yearly")    return substr(ts, 1, 4);
			if (gran == "all")       return ts;          # every one is its own bucket
			return "";                                    # none: no bucket, nothing kept
		}
		function span_seconds(s,   n, u) {
			if (s == "*") return -1;
			u = substr(s, length(s), 1); n = substr(s, 1, length(s) - 1) + 0;
			if (u == "h") return n * 3600;
			if (u == "d") return n * 86400;
			if (u == "w") return n * 604800;
			if (u == "m") return n * 2629746;
			if (u == "y") return n * 31556952;
			return 0;
		}
		BEGIN {
			np = split(policy, parts, " ");
			for (i = 1; i <= np; i++) {
				if (parts[i] == "") continue;
				split(parts[i], kv, ":");
				nrule++;
				rspan[nrule] = span_seconds(kv[1]);
				rgran[nrule] = kv[2];
			}
		}
		{
			ts[NR] = $1; ep[NR] = $2; n = NR;
		}
		END {
			# newest first, so the first snapshot in a bucket is the one kept
			for (i = n; i >= 1; i--) {
				age = now - ep[i];
				rule = 0; lower = 0;
				for (r = 1; r <= nrule; r++) {
					if (rspan[r] == -1) { rule = r; break }        # `*`: everything older
					if (age <= rspan[r]) { rule = r; break }
					lower = rspan[r];
				}
				if (rule == 0) { print "keep\t" ts[i]; continue }  # outside every span
				g = rgran[rule];
				if (g == "none") { print "del\t" ts[i]; continue }
				b = rule "|" bucket(g, ts[i], ep[i]);
				if (b in taken) print "del\t" ts[i];
				else { taken[b] = 1; print "keep\t" ts[i] }
			}
		}
	'
}

cmd_thin() {
	_go=0; _loc=""; _policy=""
	for _a in "$@"; do
		case "$_a" in
			go) _go=1 ;;
			*:*) _policy="$_policy $_a" ;;
			*) [ -z "$_loc" ] && _loc="$_a" ;;
		esac
	done
	_policy=$(printf '%s' "$_policy" | sed 's/^ //')

	if [ -n "$_loc" ]; then
		_loc=$(loc_resolve "$_loc") || err "$(no_such_location "$_loc")"
		_locs="$_loc"
	else
		_locs=$(locations_all | awk -F'\t' '{print $1}')
	fi
	_now=$(now_epoch)

	while IFS= read -r _h; do
		[ -n "$_h" ] || continue
		## kept apart: the functions called below set _h themselves
		_thin_h="$_h"
		## named explicitly -> refuse and say where to run it; swept over as
		## part of "every location" -> pass it by, it is not this Mac's to thin
		if loc_is_remote "$_h"; then
			[ -n "$_loc" ] && refuse_remote_delete "$_h" thin
			dbg "$_h is on another host -- it thins its own store"
			continue
		fi
		loc_ready "$_h" || continue
		## the CLI beats the location's THIN_POLICY_TO_KEEP (its _DEFAULT unless
		## set_location_parameters says otherwise)
		_p="$_policy"
		[ -n "$_p" ] || _p=$(loc_param "$_h" THIN_POLICY_TO_KEEP)
		[ -n "$_p" ] || continue

		_rows=$(snapshots_get "$_h" | sort -t"$(printf '\t')" -k3,3n | awk -F'\t' '{print $2"\t"$3}')
		[ -n "$_rows" ] || continue
		_dec=$(printf '%s\n' "$_rows" | thin_select "$_p" "$_now")
		_ndel=$(printf '%s\n' "$_dec" | awk -F'\t' '$1 == "del"' | count_lines)
		_nkeep=$(printf '%s\n' "$_dec" | awk -F'\t' '$1 == "keep"' | count_lines)

		printf '\n%s  policy: %s\n' "$_h" "$_p"
		printf '%-8s %-20s %s\n' ID SNAPSHOT ACTION
		printf '%s\n' "$_dec" | while IFS="$(printf '\t')" read -r _act _ts; do
			[ "$_act" = "del" ] || continue
			_id=$(snapshots_get "$_h" | awk -F'\t' -v t="$_ts" '$2 == t {print $4; exit}')
			printf '%-8s %-20s %s\n' "$_id" "$(ts_display "$_ts")" "DELETE"
		done
		note "$_nkeep kept, $_ndel to delete"

		if [ "$_go" != "1" ]; then
			note "dry run. Add the literal word 'go' to do it."
			continue
		fi
		printf '%s\n' "$_dec" | awk -F'\t' '$1 == "del" {print $2}' |
		while IFS= read -r _ts; do
			[ -n "$_ts" ] || continue
			if [ "$(loc_target "$_h")" = "local" ]; then
				run_traced tmutil deletelocalsnapshots "$_ts" || warn "$_ts: delete failed"
			else
				run_traced tmutil delete -d "$(loc_store_path "$_h")" -t "$_ts" || warn "$_ts: delete failed"
			fi
		done
		snapshots_cache_drop "$_thin_h"
	done <<_EOF
$_locs
_EOF
	return 0
}

#############################################################################
## backup   (what my-tm.sh used to do)
#############################################################################

backup_cleanup() {
	_rc=$?
	[ -n "${BACKUP_LOCK_HELD:-}" ] && rm -f "$LOCKFILE"
	cleanup_transient
	cleanup_run_dir
	exit $_rc
}

## The backup destination, resolved ONCE and then reused.  BACKUP_VOLUME
## names it outright; empty means ASK TMUTIL -- because `tmutil startbackup`
## writes to that destination whatever my-tm thinks, and a tool that backs up
## to a disk it refuses to name cannot mount it, eject it, or leave it alone
## on purpose.  Every consumer below calls this, none calls tmutil itself.
backup_volume() {
	if [ -n "${BACKUP_VOLUME_RESOLVED+x}" ]; then
		printf '%s\n' "$BACKUP_VOLUME_RESOLVED"
		return 0
	fi
	if [ -n "$BACKUP_VOLUME" ]; then
		BACKUP_VOLUME_RESOLVED="$BACKUP_VOLUME"
	else
		_bv_out=$(tmutil destinationinfo 2>/dev/null)
		## "Mount Point" is printed only while the destination is MOUNTED. A disk
		## my-tm ejected after the last backup has none, and resolving to nothing
		## silently skipped both the pre-backup mount and POST_BACKUP -- seen on
		## horse. Fall back to the destination's Name, which is always printed.
		_bv_mp=$(printf '%s\n' "$_bv_out" |
			sed -nE 's/^[[:space:]]*Mount Point[[:space:]]*:[[:space:]]*(.*)$/\1/p')
		[ -n "$_bv_mp" ] || _bv_mp=$(printf '%s\n' "$_bv_out" |
			sed -nE 's/^[[:space:]]*Name[[:space:]]*:[[:space:]]*(.*)$/\1/p')
		_bv_n=$(printf '%s\n' "$_bv_mp" | count_lines)
		case "$_bv_n" in
			0) BACKUP_VOLUME_RESOLVED="" ;;
			1) BACKUP_VOLUME_RESOLVED=$(printf '%s\n' "$_bv_mp" | sed -n '1p')
			   BACKUP_VOLUME_RESOLVED="${BACKUP_VOLUME_RESOLVED##*/}" ;;
			*) err "tmutil reports $_bv_n destinations -- name the one to act on with BACKUP_VOLUME in the config; guessing is worse than asking" ;;
		esac
	fi
	printf '%s\n' "$BACKUP_VOLUME_RESOLVED"
	return 0
}

## Time Machine's own record of the last attempt on a destination. 0 is a
## success; anything else is a failure. tmutil's exit code is NOT that answer:
## on horse `tmutil startbackup --block` exited 0 while Time Machine recorded
## 704 and wrote no snapshot at all.
TM_PREFS_PLIST="/Library/Preferences/com.apple.TimeMachine.plist"
## where mounted volumes appear; overridden by the tests only
VOLUMES_DIR="/Volumes"

tm_result_for() {
	_tr_id="${1:-}"
	[ -n "$_tr_id" ] || return 1
	[ -f "$TM_PREFS_PLIST" ] || return 1
	_tr_n=0
	while [ "$_tr_n" -lt 32 ]; do
		_tr_d=$(plutil -extract "Destinations.$_tr_n.DestinationID" raw -o - "$TM_PREFS_PLIST" 2>/dev/null) || return 1
		if [ "$_tr_d" = "$_tr_id" ]; then
			## no RESULT yet (a destination never backed up to) counts as 0
			plutil -extract "Destinations.$_tr_n.RESULT" raw -o - "$TM_PREFS_PLIST" 2>/dev/null ||
				printf '0\n'
			return 0
		fi
		_tr_n=$(( _tr_n + 1 ))
	done
	return 1
}

## the destination id tmutil knows a volume by -- matched on the volume NAME or
## on the last component of its mount point, since "Mount Point" is printed
## only while it is mounted
backup_destination_id() {
	tmutil destinationinfo 2>/dev/null | awk -v v="${1:-}" '
		/^Name/ { sub(/^[^:]*: */, ""); name = $0 }
		/^Mount Point/ { sub(/^[^:]*: */, ""); mp = $0 }
		/^ID/ { sub(/^[^:]*: */, ""); id = $0
			n = mp; sub(/.*\//, "", n)
			if (!f && (name == v || n == v)) { print id; f = 1 }
			name = ""; mp = ""; id = "" }
		END { exit(f ? 0 : 1) }'
}

## What happens to the disk when a backup finishes, for one location: its
## POST_BACKUP (set_location_parameters), else POST_BACKUP_DEFAULT. An unknown
## value is a config error, not a silent fallback.
post_backup_policy() {
	_pb_v=$(loc_param "${1:-}" POST_BACKUP)
	case "$_pb_v" in
		none|unmount|eject) printf '%s\n' "$_pb_v" ;;
		*) err "POST_BACKUP${1:+ for $1} is '$_pb_v' -- it must be none, unmount or eject" ;;
	esac
	return 0
}

## A location my-tm puts back to sleep is QUIET: a background job must not
## wake it just to look.  One rule, no allowlist -- interactive commands are
## unaffected, because someone asked.
loc_is_quiet() {
	_lq_t=$(loc_target "${1:-}" 2>/dev/null) || return 1
	case "$_lq_t" in local) return 1 ;; esac
	is_remote_target "$_lq_t" && return 1
	_lq_v=$(backup_volume)
	[ -n "$_lq_v" ] || return 1
	[ "$(basename "$_lq_t")" = "$_lq_v" ] || return 1
	[ "$(post_backup_policy "$1")" = "none" ] && return 1
	return 0
}

## Give the disk back to the hardware.  `eject` parks it at once and is the
## quietest; `unmount` leaves the device on the bus and lets the enclosure
## spin it down on its own timer, which is what an enclosure that does not
## survive an eject needs.  Retries are shared: both can lose to a straggler
## holding the volume open.
## An interrupted run leaves .inprogress / .interrupted directories behind, and
## Time Machine's structure check then refuses the whole store ("Expected
## SnapshotInProgressContainer metadata type ..."). Naming them turns an opaque
## RESULT into something actionable.
backup_leftovers_hint() {
	_bl_v="${1:-}"
	## the directory volumes appear under; a variable so the tests can look
	## somewhere they are allowed to create one
	_bl_d="${VOLUMES_DIR:-/Volumes}/$_bl_v"
	[ -n "$_bl_v" ] && [ -d "$_bl_d" ] || return 0
	_bl_n=$(find "$_bl_d" -maxdepth 1 \( -name '*.inprogress' -o -name '*.interrupted' \) 2>/dev/null | count_lines)
	[ "$_bl_n" -gt 0 ] || return 0
	note "$_bl_n interrupted leftover(s) on $_bl_v -- Time Machine refuses the store until they are gone ($US health lists them)"
	return 0
}

## The no-eject file LISTS what must not be ejected -- one name per line, a
## SET or an ENGINE, with the reserved name `all` for every set. The same
## two-level key space set_backup_parameters() uses, so there is no second
## vocabulary. A file that lists nothing suppresses nothing.
no_eject_names() {
	[ -f "$NO_EJECT_FLAGFILE" ] || return 0
	sed -e 's/#.*//' -e 's/[[:space:]]//g' "$NO_EJECT_FLAGFILE" 2>/dev/null | grep -v '^$'
}

## Is this backup's disk to be left alone? Its set's name, its engine's name
## or `all` -- any of the three.
no_eject_covers() {             # <set> [<engine>]
	no_eject_names | grep -qx -e all -e "${1:-}" ${2:+-e "$2"}
}

## Until the file became a list its EXISTENCE meant "never eject" and it was
## empty, which under the list rule would mean the opposite -- so a machine
## that had ejecting suppressed would start ejecting. The first run that meets
## an empty one writes `all` into it and says why.
no_eject_migrate() {
	[ -f "$NO_EJECT_FLAGFILE" ] && [ ! -s "$NO_EJECT_FLAGFILE" ] || return 0
	printf 'all\n' >"$NO_EJECT_FLAGFILE" 2>/dev/null ||
		{ warn "cannot write $NO_EJECT_FLAGFILE -- it is empty, which now means nothing is suppressed"; return 0; }
	msg "$NO_EJECT_FLAGFILE: wrote \`all\` (it was empty, and an empty list now suppresses nothing -- it used to suppress everything)"
}

## Add or remove names, and say what the file holds afterwards.
no_eject_set() {                # add|rm [<name>...]
	_nes_op="$1"; shift
	need_dir "$(dirname "$NO_EJECT_FLAGFILE")"
	_nes_now=$(no_eject_names)
	case "$_nes_op" in
		add)
			[ "$#" -gt 0 ] || set -- all
			for _nes_n in "$@"; do
				printf '%s\n' "$_nes_now" | grep -qx "$_nes_n" ||
					_nes_now=$(printf '%s\n%s\n' "$_nes_now" "$_nes_n")
			done ;;
		rm)
			if [ "$#" -eq 0 ]; then
				_nes_now=""
			else
				for _nes_n in "$@"; do
					_nes_now=$(printf '%s\n' "$_nes_now" | grep -vx "$_nes_n" || true)
				done
			fi ;;
	esac
	printf '%s\n' "$_nes_now" | grep -v '^$' | atomic_write "$NO_EJECT_FLAGFILE" ||
		err "cannot write $NO_EJECT_FLAGFILE"
	_nes_left=$(no_eject_names | tr '\n' ' ')
	if [ -n "$_nes_left" ]; then
		msg "not ejected from now on: ${_nes_left% }"
		why "including the unattended $BACKUP_JOB run -- \`$US backup --eject <name>\` takes one off the list"
	else
		msg "POST_BACKUP applies again after every backup"
		why "nothing is on the no-eject list any more"
	fi
}

do_post_backup() {
	_pv=$(backup_volume)
	[ -n "$_pv" ] || {
		## silence here once hid a POST_BACKUP that never ran
		warn "no backup destination to act on -- POST_BACKUP did nothing; name one with BACKUP_VOLUME in the config"
		return 0
	}
	## the location this volume IS, so its own POST_BACKUP applies: the same
	## match loc_is_quiet makes (the target's last component is the volume)
	_pv_h="${1:-}"
	[ -n "$_pv_h" ] || _pv_h=$(locations_all | awk -F'\t' -v v="$_pv" '
		$2 == "local" || $2 ~ /:/ { next }
		{ n = $2; sub(/.*\//, "", n) } n == v && !f { print $1; f = 1 }')
	_pol=$(post_backup_policy "$_pv_h")
	no_eject_migrate
	if no_eject_covers "${BACKUP_SET:-timemachine}" "${BACKUP_ENGINE:-timemachine}"; then
		msg "leaving $_pv mounted [policy $_pol suppressed by $NO_EJECT_FLAGFILE: $(no_eject_names | tr '\n' ' ')]"
		why "\`$US backup --eject <name>\` takes a name off that list and the policy applies again"
		return 0
	fi
	case "$_pol" in
		none)
			msg "leaving $_pv mounted [POST_BACKUP=none]"
			return 0 ;;
		unmount) set -- diskutil unmountDisk "/Volumes/$_pv" ;;
		eject)   set -- diskutil eject "/Volumes/$_pv" ;;
	esac
	_i=1
	while [ "$_i" -le "$EJECT_RETRIES" ]; do
		sync
		if run_traced "$@" >/dev/null 2>&1; then
			msg "$_pol done on $_pv (attempt $_i)"
			[ "$_pol" = "eject" ] &&
				why "the drive parks now; the next backup brings it back"
			[ "$_pol" = "unmount" ] &&
				why "the device stays on the bus; the enclosure spins it down on its own timer"
			return 0
		fi
		dbg "$_pol attempt $_i/$EJECT_RETRIES failed; waiting ${EJECT_WAIT}s"
		sleep "$EJECT_WAIT"
		_i=$(( _i + 1 ))
	done
	warn "could not $_pol $_pv after $EJECT_RETRIES attempts"
	return 1
}

## Hand a backup to my-tm's OWN launchd job and return at once.
##
## The work must not run as a child of whoever asked for it. A backup started
## that way had its `--block` never return and nothing after it ran -- the note
## above the launchctl pair in my-network-change_macos.sh records exactly that,
## and the unload/load there was imitating what `kickstart` does properly.
##
## NOT `kickstart -k`: -k kills a running instance first, which for a backup
## means killing the backup you were asking for.
##
## At most one per TRIGGER_MIN_AGE: a caller such as my-network-change asks on
## every network change and leaves the limit to my-tm, which keeps the record
## of when each set's backup last finished.
cmd_trigger() {
	_tr_set=$(backup_set_resolve "${1:-}") || return 1
	_tr_job=$(backup_job_label "$_tr_set")
	[ -n "$_tr_job" ] || err "no backup job is configured (BACKUP_JOB)"
	[ -f "$JOBS_DIR/$_tr_job.plist" ] ||
		err "$_tr_job is not installed, so there is nothing to ask -- $US --install writes it"
	_tr_min=$(parse_interval "$TRIGGER_MIN_AGE") ||
		err "TRIGGER_MIN_AGE is '$TRIGGER_MIN_AGE' -- give it as <N>s|m|h|d, or 0 for no limit"
	_tr_last=""; _tr_since=""
	if _tr_ep=$(last_backup_epoch "$_tr_set"); then
		_tr_age=$(( $(now_epoch) - _tr_ep ))
		_tr_last="$(ts_display "$(epoch_to_ts "$_tr_ep")"), $(human_age "$_tr_age") ago"
		_tr_since="; last one finished $_tr_last"
		if [ "$_tr_min" -gt 0 ] && [ "$_tr_age" -lt "$_tr_min" ]; then
			msg "no backup asked of $_tr_job: the last one finished $_tr_last [TRIGGER_MIN_AGE=$TRIGGER_MIN_AGE]"
			return 0
		fi
	fi
	run_traced launchctl kickstart "system/$_tr_job" ||
		err "could not ask $_tr_job to run a backup (launchctl kickstart)"
	msg "asked $_tr_job to run a backup now${_tr_since:-; no finished backup recorded}"
	why "it runs as its own launchd job, so this returns at once and the backup outlives this process"
}

## When a set's backup last finished, as `backup` saw it succeed: a failed or
## interrupted run leaves the time of the last good one.
last_backup_file() { printf '%s.%s\n' "$LAST_BACKUP_RECORD" "$1"; }   # <set>

last_backup_save() {            # <set>
	now_epoch | atomic_write "$(last_backup_file "$1")" ||
		warn "could not record this backup in $(last_backup_file "$1") -- $US trigger will ask for another one"
	return 0
}

last_backup_epoch() {           # <set> -> epoch; 1 = none recorded
	_lb=$(cat "$(last_backup_file "$1")" 2>/dev/null) || return 1
	case "$_lb" in
		""|*[!0-9]*) return 1 ;;
	esac
	printf '%s\n' "$_lb"
}
## <task>@<volume> -- split on the LAST @, so a task name may contain one.
## Printed as two tab-separated fields.
ccc_target_split() {            # <target> -> <task>\t<volume>
	case "${1:-}" in
		*@*) printf '%s\t%s\n' "${1%@*}" "${1##*@}" ;;
		*)   err "the ccc engine's BACKUP_TARGET is '<task>@<volume>'; got '${1:-}'" ;;
	esac
}

## Carbon Copy Cloner. `--watch` is what makes --start BLOCK until the task is
## finished -- CCC's own help: "Keep running and print task output until the
## task is finished" -- so it is the counterpart of tmutil's --block, and the
## disposition below runs after a backup that really ended.
backup_ccc() {                  # start|stop
	[ -x "$CCC_CLI" ] ||
		err "CCC_CLI is not an executable: $CCC_CLI -- the ccc engine needs Carbon Copy Cloner's command line tool"
	_cc=$(ccc_target_split "$BACKUP_TARGET") || return 1
	_cc_task=$(printf '%s' "$_cc" | cut -f 1)
	_cc_vol=$(printf '%s' "$_cc" | cut -f 2)

	if [ "$1" = "stop" ]; then
		run_traced "$CCC_CLI" --stop="$_cc_task"
		return 0
	fi

	[ -d "/Volumes/$_cc_vol" ] || run_traced diskutil mount "$_cc_vol" ||
		err "could not mount $_cc_vol for the ccc task '$_cc_task'"
	[ "$NOTIFY_BEGIN" = "1" ] && notify "CCC backup '$_cc_task' starting"
	run_traced "$CCC_CLI" --start="$_cc_task" --watch
	_cc_rc=$?
	if [ "$_cc_rc" = "0" ]; then
		msg "ccc task '$_cc_task' finished [rc $_cc_rc]"
		[ "$NOTIFY_END" = "1" ] && notify "CCC backup '$_cc_task' finished"
	else
		warn "ccc task '$_cc_task' FAILED [rc $_cc_rc]"
		[ "$NOTIFY_END" = "1" ] && notify "CCC backup '$_cc_task' FAILED ($_cc_rc)"
	fi
	return "$_cc_rc"
}

cmd_backup() {
	_action="${1:-}"
	shift 2>/dev/null || true
	## Each flag takes the names that FOLLOW it, so `--no-eject nightly` names
	## a set while `backup nightly --no-eject` suppresses every one. Bare
	## --no-eject writes `all`; bare --eject clears the list.
	## --set-* are the old spellings, kept working. The flag is named for what
	## it does; that it PERSISTS is said in the output.
	_be_op=""; _be_names=""; _bk_set=""
	for _a in "$@"; do
		case "$_a" in
			--no-eject|--set-no-eject)
				# shellcheck disable=SC2086  # a list of names, split on purpose
				[ -n "$_be_op" ] && no_eject_set "$_be_op" $_be_names
				_be_op="add"; _be_names="" ;;
			--eject|--set-eject)
				# shellcheck disable=SC2086  # a list of names, split on purpose
				[ -n "$_be_op" ] && no_eject_set "$_be_op" $_be_names
				_be_op="rm"; _be_names="" ;;
			-*) : ;;
			## a bare word before any flag is the SET; after one it is a
			## name for that flag's list
			*)  if [ -n "$_be_op" ]; then _be_names="$_be_names $_a"
			    else _bk_set="$_a"; fi ;;
		esac
	done
	# shellcheck disable=SC2086  # a list of names, split on purpose
	[ -n "$_be_op" ] && no_eject_set "$_be_op" $_be_names
	case "$_action" in
		start|stop) : ;;
		"") return 0 ;;
		*) err "backup takes start or stop" ;;
	esac

	## Which set, and everything it says about itself -- read ONCE, here,
	## where the arguments enter. do_post_backup and the no-eject list read
	## BACKUP_SET and BACKUP_ENGINE from here.
	BACKUP_SET=$(backup_set_resolve "$_bk_set") || return 1
	BACKUP_ENGINE=$(backup_engine_of "$BACKUP_SET") || return 1
	BACKUP_TARGET=$(backup_param "$BACKUP_SET" BACKUP_TARGET)
	PRE_BACKUP_CMD=$(backup_param "$BACKUP_SET" PRE_BACKUP_CMD)
	POST_BACKUP_CMD=$(backup_param "$BACKUP_SET" POST_BACKUP_CMD)
	## the timemachine engine's target IS its destination volume
	[ "$BACKUP_ENGINE" = "timemachine" ] && [ -n "$BACKUP_TARGET" ] &&
		BACKUP_VOLUME="$BACKUP_TARGET"
	[ "$BACKUP_SET" = "timemachine" ] || minor "backup set $BACKUP_SET [engine $BACKUP_ENGINE]"

	require_root "backup"

	if [ -e "$LOCKFILE" ]; then
		err "$LOCKFILE exists -- another run is in progress." 2
	fi
	need_dir "$(dirname "$LOCKFILE")"
	touch "$LOCKFILE" || err "cannot create $LOCKFILE"
	BACKUP_LOCK_HELD=1
	trap 'backup_cleanup' EXIT INT TERM HUP

	if [ "$_action" = "stop" ]; then
		case "$BACKUP_ENGINE" in
			ccc) backup_ccc stop ;;
			*)   run_traced tmutil stopbackup ;;
		esac
		backup_run_cmd "POST_BACKUP_CMD" "$POST_BACKUP_CMD"
		do_post_backup
		return 0
	fi

	backup_run_cmd "PRE_BACKUP_CMD" "$PRE_BACKUP_CMD"

	## Everything below this point is Time Machine's: the destination id, the
	## RESULT it records, the snapshot tables to re-read, the index to update.
	## None of it exists for another engine, so the special case sits HERE, at
	## the top of the caller, rather than as an "except when ccc" in each.
	if [ "$BACKUP_ENGINE" != "timemachine" ]; then
		backup_ccc start
		_bk_rc=$?
		[ "$_bk_rc" = "0" ] && last_backup_save "$BACKUP_SET"
		backup_run_cmd "POST_BACKUP_CMD" "$POST_BACKUP_CMD"
		do_post_backup
		return "$_bk_rc"
	fi

	_bv=$(backup_volume)
	if [ -n "$_bv" ] && [ ! -d "/Volumes/$_bv" ]; then
		run_traced diskutil mount "$_bv" || err "could not mount $_bv"
	fi
	[ "$NOTIFY_BEGIN" = "1" ] && notify "Time Machine backup starting"
	run_traced tmutil startbackup --block
	## its own name: the cache writers below set _rc
	_bk_rc=$?
	## tmutil's exit code alone is not the truth: ask Time Machine what it
	## recorded for this destination, and print both next to the conclusion
	_bk_res=""
	_bk_did=$(backup_destination_id "$_bv") && _bk_res=$(tm_result_for "$_bk_did")
	_bk_raw="rc $_bk_rc, Time Machine RESULT ${_bk_res:-?}"
	case "$_bk_rc" in
		0) if [ -n "$_bk_res" ] && [ "$_bk_res" != "0" ]; then
			   warn "Time Machine recorded a FAILURE for ${_bv:-the destination} [$_bk_raw] -- nothing was written"
			   backup_leftovers_hint "$_bv"
			   [ "$NOTIFY_END" = "1" ] && notify "Time Machine backup FAILED (RESULT $_bk_res)"
			   _bk_rc=1
		   else
			   msg "backup finished [$_bk_raw]"
			   last_backup_save "$BACKUP_SET"
			   [ "$NOTIFY_END" = "1" ] && notify "Time Machine backup finished"
		   fi ;;
		3) msg "a backup was already running [$_bk_raw]"
		   [ "$NOTIFY_END" = "1" ] && notify "Time Machine backup already in progress" ;;
		*) warn "backup FAILED [$_bk_raw]"
		   backup_leftovers_hint "$_bv"
		   [ "$NOTIFY_END" = "1" ] && notify "Time Machine backup FAILED ($_bk_rc)" ;;
	esac
	## re-read the table of the disk just backed up WHILE it is still mounted:
	## POST_BACKUP may eject it next, and a disk that is away only shows its
	## last known table
	_bk_locs=$(locations_all | awk -F'\t' -v t="/Volumes/$_bv" '$2 == t {print $1}')
	for _bk_h in $_bk_locs; do
		snapshots_cache_drop "$_bk_h"
		snapshots_get "$_bk_h" >/dev/null
	done
	## A backup my-tm did not start is STILL WRITING to that disk: parking it
	## now cuts the run off. Seen on horse -- "a backup was already running",
	## then eject, and Time Machine's run ended there.
	if [ "$_bk_rc" = "3" ]; then
		minor "leaving ${_bv:-the destination} mounted -- POST_BACKUP does not end a backup my-tm did not start"
	else
		## index BEFORE parking the disk: the walk needs it spinning, and
		## POST_BACKUP is about to stop it. tm_backup_running is deliberately not
		## consulted -- the run that just ended is our own.
		for _bk_h in $_bk_locs; do
			( index_has_new "$_bk_h" ) || continue
			msg "indexing $_bk_h before the disk is parked"
			cmd_index "$_bk_h"
		done
		backup_run_cmd "POST_BACKUP_CMD" "$POST_BACKUP_CMD"
		do_post_backup
	fi
	return "$_bk_rc"
}

#############################################################################
## add / forget / refresh
#############################################################################

## What a sparsebundle can say about itself WITHOUT being attached -- which is
## the point, since attaching one over a share costs a minute or more.
bundle_show() {
	_b="$1"; _i="${2:-}"; _n="${3:-}"
	_name=$(basename "$_b")
	_host=$(bundle_host_uuid "$_b" 2>/dev/null)
	_model=$(plutil -extract 'com\.apple\.backupd\.ModelID' raw -o - \
		"$_b/com.apple.TimeMachine.MachineID.plist" 2>/dev/null)
	_size=$(plutil -extract size raw -o - "$_b/Info.plist" 2>/dev/null)
	_last=$(stat -f '%Sm' -t '%Y-%m-%d %H:%M' "$_b" 2>/dev/null)
	printf '\n'
	[ -n "$_i" ] && med "[$_i/$_n] $_name"
	[ -n "$_i" ] || med "$_name"
	minor "path        $_b"
	if bundle_is_mine "$_b"; then
		minor "belongs to  THIS Mac"
	else
		minor "belongs to  another Mac (HostUUID ${_host:-unknown})"
	fi
	[ -n "$_model" ] && minor "model       $_model"
	[ -n "$_size" ] && minor "capacity    $(human_bytes "$_size")"
	[ -n "$_last" ] && minor "last change $_last"
	if locations_registered | awk -F'\t' -v b="$_b" '$2 == b {f = 1} END {exit(f ? 0 : 1)}'; then
		minor "registered  yes, already known to my-tm"
	else
		minor "registered  no"
	fi
	return 0
}

## Offer each Time Machine bundle found in a directory, one at a time.
## Its own variables are prefixed: add_one below sets _n and _b as well, and
## shell has no locals -- the count changed under the loop and it walked off
## the end of the list.
add_pick() {
	_pk_list="$1"
	_pk_n=$(printf '%s\n' "$_pk_list" | count_lines)
	_pk_i=1
	_pk_added=0
	_pk_asked=0
	while [ "$_pk_i" -le "$_pk_n" ]; do
		_pk_b=$(printf '%s\n' "$_pk_list" | sed -n "${_pk_i}p")
		bundle_show "$_pk_b" "$_pk_i" "$_pk_n"
		printf 'add / skip / back / quit  [a/s/b/q]? ' >&2
		## Whether anyone is there to answer is decided by whether an answer
		## ARRIVES, not by whether stdin is a terminal: answers piped in are a
		## perfectly good way to drive this, and EOF is the honest signal that
		## nobody is choosing.
		if ! read -r _pk_ans; then
			printf '\n' >&2
			if [ "$_pk_asked" = "0" ]; then
				note "$_pk_n Time Machine backups here, and nothing to answer with; add one by name:"
				printf '%s\n' "$_pk_list" | while IFS= read -r _pk_lb; do
					[ -n "$_pk_lb" ] && minor "$US add $_pk_lb"
				done
				return 1
			fi
			break
		fi
		_pk_asked=1
		case "$_pk_ans" in
			a|A)
				if add_one "$_pk_b" ""; then _pk_added=$(( _pk_added + 1 )); fi
				_pk_i=$(( _pk_i + 1 ))
				;;
			s|S|"") _pk_i=$(( _pk_i + 1 )) ;;
			b|B)
				if [ "$_pk_i" -gt 1 ]; then _pk_i=$(( _pk_i - 1 )); else note "already at the first one"; fi
				;;
			q|Q) break ;;
			*) warn "answer a, s, b or q" ;;
		esac
	done
	note "$_pk_added added"
	return 0
}

cmd_add() {
	_folder="${1:-}"; _handle="${2:-}"
	[ -n "$_folder" ] || err "add needs a <FOLDER> (or host:/path), optionally a <HANDLE>"

	## A directory that CONTAINS Time Machine bundles rather than being a store
	## itself: offer what is in it instead of refusing.
	if ! is_remote_target "$_folder" && ! is_image_target "$_folder"; then
		_probe=$(abs_path "$_folder")
		if [ -d "$_probe" ] && [ ! -f "$_probe/backup_manifest.plist" ]; then
			_found=""
			for _sb in "$_probe"/*.sparsebundle; do
				[ -d "$_sb" ] || continue
				_found="$_found$_sb
"
			done
			_found=$(printf '%s' "$_found" | grep -v '^$' || true)
			if [ -n "$_found" ]; then
				add_pick "$_found"
				return $?
			fi
		fi
	fi
	add_one "$_folder" "$_handle"
	return $?
}

add_one() {
	_folder="${1:-}"; _handle="${2:-}"

	if ! is_remote_target "$_folder"; then
		_folder=$(abs_path "$_folder")
		[ -d "$_folder" ] || err "$_folder: not a directory"
	fi
	if [ -z "$_handle" ]; then
		if is_remote_target "$_folder"; then
			_handle=$(slug "$(remote_host "$_folder")")
		elif is_image_target "$_folder"; then
			## "macado.sparsebundle" would slug to "macado-sparsebundle"
			_handle=$(slug "$(basename "$_folder" | sed 's/\.[^.]*$//')")
		else
			_handle=$(slug "$(basename "$_folder")")
		fi
	fi
	handle_is_sane "$_handle" ||
		err "'$_handle' cannot be a handle: letters, digits, '-', '.' and '@' only, and not starting with '-' or '.'. It names a directory under $FIRMLINK and several cache files."
	if is_image_target "$_folder" && _ad_nv=$(network_volume_of "$_folder"); then
		_ad_h=$(network_mount_host "$_ad_nv")
		err "$_folder is on a network share (${_ad_h:-another host}) -- read it where it is stored: $US add ${_ad_h:-<host>}:<path on ${_ad_h:-that host}>/$(basename "$_folder")"
	fi
	is_id_word "$_handle" &&
		err "'$_handle' reads like a snapshot ID (6-8 characters, all from the ID alphabet), so my-tm could never tell them apart. Try '$_handle-tm'."
	## Same reason, the other collision: a bare word that is a command is read
	## as the command before anything knows the locations, so a store called
	## `backup` could never be reached by its handle.
	is_command "$_handle" &&
		err "'$_handle' is a command, so my-tm could never tell them apart -- \`$US $_handle\` would run the command. Try '$_handle-tm'."
	## awk's `exit` still runs END, so END's status would win -- use a flag
	locations_registered | awk -F'\t' -v h="$_handle" '$1 == h {f = 1} END {exit(f ? 0 : 1)}' &&
		err "handle '$_handle' is already registered"

	## probe before writing anything
	if is_remote_target "$_folder"; then
		## The store is on ANOTHER host, so ask that host. Testing "$_folder"
		## here tests a path of the form `ada:/Volumes/...` against this
		## machine's filesystem, where it can never exist -- which reported
		## "it does not look like a sparsebundle" about a path nothing had
		## looked at, for a bundle that was perfectly fine on ada.
		_ad_rh=$(remote_host "$_folder"); _ad_rp=$(remote_path "$_folder")
		if ! remote_reachable "$_ad_rh"; then
			minor "$_ad_rh is not reachable right now -- registering it unchecked"
		elif is_image_target "$_folder"; then
			# shellcheck disable=SC2029  # the path is expanded HERE on purpose
			if ssh_batch "$_ad_rh" "test -f '$_ad_rp/Info.plist'" >/dev/null 2>&1; then
				minor "disk image store on $_ad_rh"
			else
				warn "$_ad_rp has no Info.plist on $_ad_rh -- it does not look like a sparsebundle"
			fi
		fi
	elif is_image_target "$_folder"; then
		## a store inside a disk image: its manifest is only readable once the
		## image is attached, but Info.plist identifies it without attaching
		if [ -f "$_folder/Info.plist" ]; then
			minor "disk image store, uuid $(plutil -extract uuid raw -o - "$_folder/Info.plist" 2>/dev/null)"
		else
			warn "$_folder has no Info.plist -- it does not look like a sparsebundle"
		fi
	else
		_vols=$(manifest_parse "$_folder" 2>/dev/null | awk -F'\t' '{print $5}' | sort -u | tr '\n' ' ')
		if [ -z "$(printf '%s' "$_vols" | tr -d ' ')" ]; then
			warn "$_folder has no readable backup_manifest.plist -- adding it anyway, but it may not be a Time Machine store"
		else
			minor "volumes: $(printf '%s' "$_vols" | sed 's/ $//')"
		fi
	fi

	_f=$(locations_file)
	locations_writable "add $_folder${2:+ $2}"
	{
		[ -f "$_f" ] && cat "$_f"
		printf '%s\t%s\t\n' "$_handle" "$_folder"
	} | atomic_write "$_f" || err "cannot write $_f"
	locations_run_cache_drop
	msg "added location '$_handle' -> $_folder"

	if ! is_remote_target "$_folder"; then
		## Scanned THROUGH the cache, not counted with snap_names: the store is
		## open right now -- an image was just attached for its uuid, which costs
		## minutes -- and counting alone would throw that away, leaving the next
		## status a blank row for a location that was just added.
		_rows=$(snapshots_get "$_handle")
		_n=$(printf '%s\n' "$_rows" | count_lines)
		minor "$_n snapshots"
		[ "$_n" -gt 0 ] &&
			why "kept, so '$US' shows this store without opening it again"
	fi
	return 0
}

cmd_forget() {
	_handle="${1:-}"
	[ -n "$_handle" ] || err "forget needs a <HANDLE>"
	_f=$(locations_file)
	[ -f "$_f" ] || err "no locations file at $_f"
	awk -F'\t' -v h="$_handle" '$1 == h {found = 1} END {exit(found ? 0 : 1)}' "$_f" ||
		err "$_handle: not a registered location"
	locations_writable "forget $_handle"
	awk -F'\t' -v h="$_handle" '$1 != h' "$_f" | atomic_write "$_f" || err "cannot write $_f"
	locations_run_cache_drop
	msg "forgot location '$_handle' -- no backup was touched"
	why "deleting snapshots is a different verb: $US rm <ID> go"
	return 0
}

cmd_refresh() {
	_only="${1:-}"
	if [ -n "$_only" ]; then
		_only=$(loc_resolve "$_only" adhoc) || err "$(no_such_location "$1")"
	fi
	## re-read every table that CAN be read; a disk that is away keeps its last
	## known one, since nothing could replace it
	for _rf_h in ${_only:-$(locations_all | awk -F'\t' '{print $1}')}; do
		loc_reachable "$_rf_h" && snapshots_cache_drop "$_rf_h"
	done
	## drop remembered per-file facts too: refresh is what someone reaches
	## for when they suspect my-tm is telling them something stale or wrong
	for _d in $(cache_read_dirs); do
		rm -f "$_d/index/versions.tsv" 2>/dev/null
	done
	for _ph in $(locations_all | awk -F'\t' '{print $1}'); do
		[ -n "$_only" ] && [ "$_ph" != "$_only" ] && continue
		loc_reachable "$_ph" && vs_prune "$_ph"
	done
	if [ -n "$_only" ]; then
		snapshots_get "$_only" >/dev/null
		tm_refresh "$_only"
	else
		snapshots_all >/dev/null
		tm_refresh
	fi
	msg "caches and $(tm_root) rebuilt"
	for _rh in ${_only:-$(locations_all | awk -F'\t' '{print $1}')}; do
		( jobs_blind_on "$_rh" ) &&
			note "built $_rh; the jobs cannot see into it to keep it current -- JOBS_RUN_WITH_FULL_DISK_ACCESS=1"
	done
	return 0
}

#############################################################################
## --setup   (changes Time Machine's OWN configuration)
#############################################################################

cmd_setup() {
	case "${1:-}" in
		--help|-h)
			cat <<_EOF
usage: $US --setup [OPTIONAL] parameters.

Interactive when given no flags. The scriptable form:

  --add-destination <PATH>     add a Time Machine destination
  --rm-destination <ID|PATH>   remove one
  --enable | --disable         automatic backups on/off
  --exclude <PATH> [-p]        exclude a path (-p: sticky, survives a move)
  --unexclude <PATH>           remove an exclusion
  --is-excluded <PATH>         ask about one path
  --quota <GB>                 cap how much of a shared disk this Mac may use
_EOF
			return 0
			;;
		--add-destination) shift; require_root "--setup --add-destination"
			run_traced tmutil setdestination -a "$1"; return $? ;;
		--rm-destination) shift; require_root "--setup --rm-destination"
			run_traced tmutil removedestination "$1"; return $? ;;
		--enable)  require_root "--setup --enable";  run_traced tmutil enable;  return $? ;;
		--disable) require_root "--setup --disable"; run_traced tmutil disable; return $? ;;
		--exclude) shift
			_p="$1"; _sticky=""
			[ "${2:-}" = "-p" ] && _sticky="-p"
			if [ -n "$_sticky" ]; then run_traced tmutil addexclusion -p "$_p"; else run_traced tmutil addexclusion "$_p"; fi
			return $? ;;
		--unexclude) shift; run_traced tmutil removeexclusion "$1"; return $? ;;
		--is-excluded) shift; run_traced tmutil isexcluded "$1"; return $? ;;
		--quota) shift; require_root "--setup --quota"
			run_traced tmutil setquota "$1"; return $? ;;
	esac

	msg "Time Machine setup -- nothing is written without your confirmation"
	printf '\n'
	med "destinations now:"
	tmutil destinationinfo 2>/dev/null | sed 's/^/    /' || minor "(none configured)"
	printf '\n'
	med "automatic backups:"
	_auto=$(defaults read /Library/Preferences/com.apple.TimeMachine AutoBackup 2>/dev/null || echo "?")
	minor "AutoBackup = $_auto  (1 = on)"
	_iv=$(defaults read /Library/Preferences/com.apple.TimeMachine AutoBackupInterval 2>/dev/null || echo "?")
	minor "AutoBackupInterval = $_iv seconds"
	printf '\n'
	med "exclusions (first 20):"
	tmutil listexclusions 2>/dev/null | head -n 20 | sed 's/^/    /' ||
		minor "(cannot list exclusions -- Full Disk Access?)"
	printf '\n'
	note "to change any of it, see: $US --setup --help"
	return 0
}

#############################################################################
## JOB PLISTS
#############################################################################

## the <key>…</key> block for a BACKUP_SCHEDULE-style string
plist_schedule() {
	_sched="$1"
	_runatload=0; _interval=""; _cal=""; _wd=""
	for _tok in $_sched; do
		case "$_tok" in
			on-boot) _runatload=1 ;;
			Mon) _wd=1 ;; Tue) _wd=2 ;; Wed) _wd=3 ;; Thu) _wd=4 ;;
			Fri) _wd=5 ;; Sat) _wd=6 ;; Sun) _wd=0 ;;
			[0-9]*[smhd]) _interval=$(parse_interval "$_tok") ;;
			[0-9][0-9]:[0-9][0-9])
				_hh="${_tok%%:*}"; _mm="${_tok##*:}"
				_cal="$_cal		<dict>
"
				[ -n "$_wd" ] && _cal="$_cal			<key>Weekday</key><integer>$_wd</integer>
"
				_cal="$_cal			<key>Hour</key><integer>$(printf '%d' "$_hh")</integer>
			<key>Minute</key><integer>$(printf '%d' "$_mm")</integer>
		</dict>
"
				_wd=""
				;;
			*) warn "unknown schedule token: $_tok" ;;
		esac
	done
	[ "$_runatload" = "1" ] && printf '\t<key>RunAtLoad</key>\n\t<true/>\n'
	[ -n "$_interval" ] && printf '\t<key>StartInterval</key>\n\t<integer>%s</integer>\n' "$_interval"
	if [ -n "$_cal" ]; then
		printf '\t<key>StartCalendarInterval</key>\n\t<array>\n%s\t</array>\n' "$_cal"
	fi
	return 0
}

## The name my-fda knows a launcher by: JOBS_LAUNCHER is my-fda's
## .../my-fda-<NAME>. 1 for any other shape -- the launcher an older my-tm
## built for itself among them.
launcher_name() { # <launcher path>
	case "${1##*/}" in
		my-fda-?*) printf '%s\n' "${1##*/my-fda-}" ;;
		*) return 1 ;;
	esac
}

## Is someone at this terminal? (a remote --install over ssh is not; a
## function, so the suite can answer it)
at_terminal() { [ -t 0 ] && [ -t 1 ]; }

## Have my-fda's launcher at LAUNCHER run MY-TM-PATH. my-fda builds, signs
## and installs it (root:wheel 755, refusing any uid but root) and holds its
## grant; my-tm only asks. One that exists is never rebuilt here: a rebuild
## is a new program to macOS and loses the grant, so one that runs another
## program is not used, and the commands that rebuild it are printed.
## 1 when the jobs cannot run through it: no FDA_CMD, my-fda failed, or the
## launcher runs another program.
launcher_install() { # <launcher> <my-tm path>
	_li_path="$1"; _li_bin="$2"
	_li_name=$(launcher_name "$_li_path") ||
		{ warn "JOBS_LAUNCHER=$_li_path is not a my-fda launcher (.../my-fda-<NAME>)"; return 1; }
	_li_c=$(command -v "$FDA_CMD" 2>/dev/null) ||
		{ warn "JOBS_RUN_WITH_FULL_DISK_ACCESS=1, but $FDA_CMD is not here (FDA_CMD) -- it creates the launcher"; return 1; }
	if [ ! -e "$_li_path" ]; then
		run_traced "$_li_c" create "$_li_name" "$_li_bin" ||
			{ warn "$FDA_CMD create $_li_name $_li_bin failed -- no launcher"; return 1; }
		[ -x "$_li_path" ] ||
			{ warn "$FDA_CMD created no $_li_path -- JOBS_LAUNCHER must name where it puts my-fda-$_li_name"; return 1; }
		why "a new launcher is a new program to macOS: it needs its own grant"
	fi
	_li_e=$(tmp_file fda) || return 1
	_li_row=$("$_li_c" status "$_li_name" 2>"$_li_e"); _li_rc=$?
	if [ "$_li_rc" != "0" ]; then
		warn "$FDA_CMD status $_li_name failed [$_li_rc], the launcher is used as it is: $(cat "$_li_e")"
		return 0
	fi
	minor "launcher:   $_li_row"
	case "$_li_row" in
		"$_li_name  $_li_bin  "*) : ;;
		*) warn "$_li_path runs another program than $_li_bin -- to rebuild it: $FDA_CMD destroy $_li_name go, then my-tm --install go, then grant it again"
		   return 1 ;;
	esac
	case "$_li_row" in
		*"  grant none  "*)	# nobody here to drag it in, or my-fda add failed: a TODO
			if ! { at_terminal && run_traced "$_li_c" add "$_li_path"; }; then
				todo "grant it Full Disk Access: $FDA_CMD add $_li_path, at the Mac's screen"
			fi ;;
	esac
	return 0
}

## The program the jobs run, into JOB_PROGRAM: my-fda's launcher when the
## jobs run with Full Disk Access and it can be had, else my-tm itself -- and
## then JOBS_RUN_WITH_FULL_DISK_ACCESS is 0 for the rest of this run, so
## nothing after it counts on the access.
job_program_install() {
	JOB_PROGRAM="$MY_TM_BIN"
	[ "$JOBS_RUN_WITH_FULL_DISK_ACCESS" = "1" ] || return 0
	if launcher_install "$JOBS_LAUNCHER" "$MY_TM_BIN"; then
		JOB_PROGRAM="$JOBS_LAUNCHER"
		return 0
	fi
	JOBS_RUN_WITH_FULL_DISK_ACCESS=0
	why "JOBS_RUN_WITH_FULL_DISK_ACCESS dropped to 0 for this run: the jobs run my-tm without the grant, and what needs it reports as refused"
}

## What --uninstall does to the launcher: my-fda deletes it with its grant.
## A launcher of another shape, or no FDA_CMD here, gets the step printed.
launcher_uninstall() { # <launcher>
	_lu_name=$(launcher_name "$1") ||
		{ todo "remove $1 and its Full Disk Access entry: it is no my-fda launcher"; return 1; }
	command -v "$FDA_CMD" >/dev/null 2>&1 ||
		{ todo "remove the launcher and its grant: $FDA_CMD destroy $_lu_name go"; return 1; }
	run_traced "$FDA_CMD" destroy "$_lu_name" go
}

## How the jobs will reach the stores, as --install shows it. A function, so
## the suite can read it without root.
install_access_plan() {
	if [ "$JOBS_RUN_WITH_FULL_DISK_ACCESS" = "1" ]; then
		minor "access:     JOBS_RUN_WITH_FULL_DISK_ACCESS=1 -- the jobs run through $JOBS_LAUNCHER"
	else
		minor "access:     JOBS_RUN_WITH_FULL_DISK_ACCESS=0 -- the jobs run my-tm directly"
		why "without Full Disk Access a job cannot read a store on a network volume, nor verify checksums"
	fi
	return 0
}

## The Little Snitch rules the jobs need, one line each, and which are
## missing (SNITCH_MISSING: their ports). The jobs reach every ssh location
## with ssh -- scp runs ssh too -- as root, and nobody is at the screen to
## answer an alert, so the rule must be there first: any program via ssh (the
## launcher or my-tm in front of it), owner system (root, in Little Snitch), on the port ssh itself
## resolves for the host. ANY host, not the location's: Little Snitch names one
## address differently from one connection to the next, and a rule for the
## other name still holds the job. Nothing when LITTLE_SNITCH is "" or absent.
snitch_plan() {
	SNITCH_MISSING=""; SNITCH_CMD=""
	[ -n "$LITTLE_SNITCH" ] || return 0
	SNITCH_CMD=$(command -v "$LITTLE_SNITCH" 2>/dev/null) || {
		minor "snitch:     $LITTLE_SNITCH not found -- no Little Snitch rule checked (LITTLE_SNITCH)"
		return 0
	}
	## A set that runs CCC makes my-tm the parent of a new network program,
	## and Little Snitch names the script at the top of the tree. A daemon
	## has nobody at the screen to answer the alert, so it would simply stop
	## talking. The rule cannot be written from here -- which host CCC needs
	## is only known once it has tried -- so the gap is NAMED, not guessed.
	for _sp_s in $(backup_sets_all); do
		[ "$(backup_param "$_sp_s" BACKUP_ENGINE)" = "ccc" ] || continue
		if "$SNITCH_CMD" list 2>/dev/null | grep -q 'via [^ ]*ccc '; then
			minor "snitch:     ccc has a rule (backup set $_sp_s)"
		else
			minor "snitch:     backup set $_sp_s runs ccc, and ccc has no rule yet"
			## a status line, not an echoed command, so this is minor() and not
			## why(): a VRB-gated explanation of a gap this consequential would
			## be invisible in exactly the run that needs it
			minor "            a daemon cannot answer an alert; after its first run:"
			minor "            $LITTLE_SNITCH log ccc --denied, then allow go"
		fi
		break
	done

	_sp_ports=$(locations_all | awk -F'\t' '{print $2}' | while IFS= read -r _sp_t; do
		is_remote_target "$_sp_t" || continue
		ssh -G "$(remote_host "$_sp_t")" </dev/null 2>/dev/null | awk '$1 == "port" { print $2; exit }'
	done | sort -n -u)
	[ -n "$_sp_ports" ] || return 0
	## only this shape counts: a rule for one script misses the launcher, one
	## for an address misses the next name the same host is given
	_sp_have=$("$SNITCH_CMD" list 2>/dev/null | grep '	any via [^ ]*ssh ' | grep ' any ' |
		grep -E ' (system|anyone)( |$)')
	for _sp_p in $_sp_ports; do
		if printf '%s\n' "$_sp_have" | grep -q " tcp/$_sp_p "; then
			minor "snitch:     any via ssh -> any host, tcp/$_sp_p, owner system: in place"
		else
			minor "snitch:     any via ssh -> any host, tcp/$_sp_p, owner system: missing"
			SNITCH_MISSING="$SNITCH_MISSING $_sp_p"
		fi
	done
	return 0
}

## Write the rules snitch_plan found missing.
snitch_write() {
	for _sw_p in $SNITCH_MISSING; do
		if "$SNITCH_CMD" allow go any any --port "$_sw_p" --via ssh --owner system; then
			msg "allowed in Little Snitch: any via ssh -> any host, tcp/$_sw_p, owner system"
		else
			warn "the Little Snitch rule any via ssh -> any host, tcp/$_sw_p was not written -- a job reaching an ssh location waits for an alert nobody answers"
		fi
	done
	return 0
}

## The LaunchDaemon plist for one job, on stdout. Both output streams are
## captured -- <label>.log for stdout, <label>.err for stderr: a job without
## StandardOutPath discards everything it prints, and health reports on stdout.
## With MY_LOAD set, my-tm's arguments start with --cpu-budget: the job waits
## in my-load's CPU budget (cpu_budget_enter).
job_plist() {
	_jp_label="$1"; _jp_sched="$2"; shift 2
	[ -n "$MY_LOAD" ] && set -- --cpu-budget "$@"
	_jp_args=""
	for _jp_a in "$@"; do
		_jp_args="$_jp_args		<string>$_jp_a</string>
"
	done
	printf '<?xml version="1.0" encoding="UTF-8"?>\n'
	printf '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
	## WHO installed this job, so it has one owner. my-rollout owns every
	## eu.no-panic.* job it finds in the LINKS; a job a TOOL writes says so in
	## this one line and is left to the tool. Without it, these three were
	## "nobody's", and every run offered to adopt them -- which would have made
	## two owners of each. Every comparison ignores the line (same_plist).
	printf '<!-- installed by %s --install (%s) on %s, %s: generated, build %s -->\n' \
		"$US" "$(id -un)" "$(hostname -s 2>/dev/null || hostname)" \
		"$(date '+%Y-%m-%d %H:%M %z')" "$(build_id)"
	printf '<plist version="1.0">\n<dict>\n'
	printf '\t<key>Label</key>\n\t<string>%s</string>\n' "$_jp_label"
	printf '\t<key>ProgramArguments</key>\n\t<array>\n\t\t<string>%s</string>\n%s\t</array>\n' \
		"${JOB_PROGRAM:-$MY_TM_BIN}" "$_jp_args"
	plist_schedule "$_jp_sched"
	printf '\t<key>StandardOutPath</key>\n\t<string>%s/%s.log</string>\n' "$LOG_DIR_ROOT" "$_jp_label"
	printf '\t<key>StandardErrorPath</key>\n\t<string>%s/%s.err</string>\n' "$LOG_DIR_ROOT" "$_jp_label"
	printf '</dict>\n</plist>\n'
}

## cpu_budget_enter <args>: --cpu-budget, the jobs' first argument. Become
## `MY_LOAD run --cores 0 --priority 9 "my-tm <args>" -- my-tm <args>`, the same
## pid, so the job waits only while my-load's CPU budget is overrun or a run of
## priority 9+ is ahead -- and the launcher that started it still holds it, its
## Full Disk Access with it. Returns when MY_LOAD is "", and with a warning when
## its `budget` fails: the job then runs at once, never not at all.
## main calls it through eval, with the run's own arguments (CPU_BUDGET_ARGV).
# shellcheck disable=SC2120
cpu_budget_enter() {
	if [ -z "$MY_LOAD" ]; then
		dbg "MY_LOAD is \"\" -- --cpu-budget: started at once"
		return 0
	fi
	_cb_out=$("$MY_LOAD" budget 2>&1 </dev/null); _cb_rc=$?
	if [ "$_cb_rc" -ne 0 ]; then
		_cb_last=$(printf '%s\n' "$_cb_out" | sed -n '$p')
		warn "--cpu-budget: started at once, outside my-load's CPU budget -- \`$MY_LOAD budget\` rc $_cb_rc: ${_cb_last:-no output}"
		return 0
	fi
	_cb_self=$(abs_path "$0")
	dbg "waiting in my-load's CPU budget: $MY_LOAD run --cores 0 --priority 9 \"$US $*\" -- $_cb_self $*"
	exec "$MY_LOAD" run --cores 0 --priority 9 "$US $*" -- "$_cb_self" "$@"
}

## same_plist <new> <installed> -- the same job: equal but for the installer
## line, which the installed one must HAVE. So a stamp written a day later is
## not a change, and a copy from before this line existed IS one -- it gets
## the line on the next --install.
same_plist() {
	grep -q '^<!-- installed by ' "$2" 2>/dev/null &&
		[ "$(grep -v '^<!-- installed by ' "$1")" = "$(grep -v '^<!-- installed by ' "$2")" ]
}

## write_job <label> <schedule> <arg>...
write_job() {
	_label="$1"; _sched="$2"; shift 2
	_prog="${JOB_PROGRAM:-$MY_TM_BIN}"
	_pl="$JOBS_DIR/$_label.plist"
	_wj_new=$(tmp_file job) || return 1
	job_plist "$_label" "$_sched" "$@" >"$_wj_new" || { rm -f "$_wj_new"; return 1; }
	## the RENDERED plist is linted, before anything is installed: a plist that
	## does not parse, written straight to its place, is a job launchd drops
	if ! plutil -lint "$_wj_new" >/dev/null 2>&1; then
		rm -f "$_wj_new"
		warn "the plist for $_label did not lint -- $_pl left as it was"
		return 1
	fi
	## Nothing to do is the common case, and reloading a job that did not
	## change stops a backup or an index walk for no reason.
	if same_plist "$_wj_new" "$_pl"; then
		minor "job $_label is current"
		rm -f "$_wj_new"
		return 0
	fi
	atomic_write "$_pl" <"$_wj_new" || { rm -f "$_wj_new"; return 1; }
	rm -f "$_wj_new"
	## 0644 root:wheel, as every job of this kind: atomic_write takes the mode
	## from the directory, which gives 0640 here, and an installed job is the
	## one thing anyone must be able to compare with its source without root.
	chmod 0644 "$_pl" 2>/dev/null
	msg "installed job $_label"
	minor "$_pl -> $_prog $*"
	run_traced launchctl unload "$_pl" >/dev/null 2>&1
	run_traced launchctl load "$_pl" >/dev/null 2>&1 || warn "could not load $_label"
	return 0
}

#############################################################################
## --install / --uninstall
#############################################################################

SYNTH_COMMENT="# my-tm: browse Time Machine snapshots as directories, see \`my-tm --help\`"

## Where --install puts the config it was run with. A plain run -- no --config,
## no $MY_TM_CONFIG -- that already finds one needs no copy: a second copy only
## drifts. Where the two differ, the user merges them; nothing is overwritten.
install_config() {
	_ic_src="$1"
	[ -n "$_ic_src" ] || return 0
	_ic_plain=$(config_search_first 2>/dev/null | tail -n 1)
	if [ -n "$_ic_plain" ]; then
		if cmp -s "$_ic_src" "$_ic_plain"; then
			minor "config:     $_ic_plain"
		else
			warn "a plain '$US' reads $_ic_plain, not $_ic_src"
			minor "merge them: vimdiff $_ic_src $_ic_plain"
		fi
		return 0
	fi
	_ic_dst="$SITE_CONF_DIR/my-tm.conf"
	if [ -f "$_ic_dst" ]; then
		if ! cmp -s "$_ic_src" "$_ic_dst"; then
			warn "$_ic_dst exists and differs -- left as it is"
			minor "merge them: vimdiff $_ic_src $_ic_dst"
		fi
	elif [ -d "$SITE_CONF_DIR" ]; then
		run_traced cp "$_ic_src" "$_ic_dst" && minor "copied $_ic_src -> $_ic_dst"
	else
		warn "$SITE_CONF_DIR does not exist -- the config was not copied"
		return 0
	fi
	## a copy a plain run will not read is no help: offer where it does look.
	## The site's offer directory is reached too, the way its note says.
	if [ "$_ic_dst" = "$CONFIG_OFFER_DIR/my-tm.conf" ] && config_offer_paths | grep -qxF "$_ic_dst"; then
		[ -z "$CONFIG_OFFER_NOTE" ] || minor "$_ic_dst: $CONFIG_OFFER_NOTE"
	elif ! config_search_paths | grep -qxF "$_ic_dst"; then
		warn "a plain '$US' will not look at $_ic_dst"
		note "put it where it does look, most common place first:"
		config_offer_paths | while IFS= read -r _ic_p; do
			if [ -f "$_ic_p" ]; then _ic_how="vimdiff"; else _ic_how="cp"; fi
			if [ "$_ic_p" = "$CONFIG_OFFER_DIR/my-tm.conf" ] && [ -n "$CONFIG_OFFER_NOTE" ]; then
				minor "$_ic_how $_ic_dst $_ic_p   ($CONFIG_OFFER_NOTE)"
			else
				minor "$_ic_how $_ic_dst $_ic_p"
			fi
		done
	fi
	return 0
}

## Where --install writes the defaults on a host with no config at all: the
## first offered place a plain run SEARCHES. Never the site's offer directory:
## a file there is read only once another tool links it (CONFIG_OFFER_NOTE),
## and every machine shares it -- one host's neutral defaults do not belong there.
config_bootstrap_path() {
	_cb_all=$(config_search_paths)
	while IFS= read -r _cb_p; do
		printf '%s\n' "$_cb_all" | grep -qxF -- "$_cb_p" && { printf '%s\n' "$_cb_p"; return 0; }
	done <<_EOF
$(config_offer_paths)
_EOF
	printf '%s/my-tm.conf\n' "$SITE_CONF_DIR"
}

cmd_install() {
	_go=0; _host=""
	for _a in "$@"; do
		case "$_a" in
			go) _go=1 ;;
			*) _host="$_a" ;;
		esac
	done

	if [ -n "$_host" ]; then
		install_remote "$_host" "$_go"
		return $?
	fi

	require_root "--install"
	if [ -z "$CONFIG_SOURCED" ]; then
		## A host that has never run my-tm has no config, and refusing here made
		## --install <HOST> impossible to bootstrap over ssh: the one command
		## meant to set a machine up demanded that the machine be set up. Write
		## the defaults and carry on -- they are neutral, which is why the run
		## ends by telling someone to look at them.
		_ic_new=$(config_bootstrap_path)
		need_dir "$(dirname "$_ic_new")" || err "cannot create $(dirname "$_ic_new") for the config"
		_default_config_content >"$_ic_new" || err "cannot write $_ic_new"
		msg "no config found -- wrote the defaults to $_ic_new"
		## in force from here on, so the rest of this install uses what was written
		# shellcheck source=/dev/null
		. "$_ic_new"
		CONFIG_SOURCED="$_ic_new"
		todo "review $_ic_new -- job labels, directories and the group are site-specific, and these defaults are neutral"
	else
		## the normal case on every install after the first: said, not warned --
		## a yellow line on a routine run teaches the reader to skip yellow lines
		minor "config:     ${CONFIG_SOURCED# } -- already in place, the defaults were not written"
	fi
	## the pair, which is how one config serves a site and a machine at once
	note "a shared config may sit beside a host's own: <file>.GLOBAL is read first, <file> on top"
	why "so site values go in my-tm.conf.GLOBAL and only what is true of THIS Mac in my-tm.conf"

	MY_TM_BIN=$(abs_path "$0")
	## the daemons log where the config says, like every other my-tm run
	LOG_DIR_ROOT="$LOG_DIR"
	_group="$TM_GROUP"
	[ -n "$_group" ] || _group=$(id -gn "$(invoking_user)" 2>/dev/null || echo wheel)
	_synth="/etc/synthetic.conf"
	_fl="${FIRMLINK#/}"
	_target="${MOUNT_ROOT#/}"
	case "$_target" in
		var/*) _target="private/$_target" ;;
	esac

	msg "my-tm --install$([ "$_go" = "1" ] || printf ' (dry run -- add the word go to do it)')"
	minor "binary:     $MY_TM_BIN"
	minor "cache:      $CACHE_DIR  (root:$_group $CACHE_MODE)"
	minor "mounts:     $MOUNT_ROOT"
	minor "firmlink:   $FIRMLINK -> /$_target  (via $_synth, after a reboot)"
	minor "jobs:       $MAINT_JOB${HEALTH_INTERVAL:+, $HEALTH_JOB}$(backup_jobs_all | sed 's/^/, /' | tr -d '\n')"
	minor "tree:       built by $MAINT_JOB on its first run, not here"
	minor "logs:       $LOG_DIR_ROOT"
	minor "exclude:    $CACHE_DIR from Time Machine backups"
	install_access_plan
	snitch_plan

	## a job must not run a binary anyone but root can rewrite
	if path_is_user_writable "$MY_TM_BIN"; then
		err "$MY_TM_BIN is inside a group- or world-writable tree ($(path_user_writable_at "$MY_TM_BIN")), so a LaunchDaemon running it as root would execute whatever someone puts there. Put my-tm somewhere only root can write and run --install from there; for a remote host, REMOTE_INSTALL_DIR_DEFAULT or the 3rd field of locations.tsv chooses where."
	fi
	## the same for the launcher, which runs as root AND holds Full Disk Access
	if [ "$JOBS_RUN_WITH_FULL_DISK_ACCESS" = "1" ] && path_is_user_writable "$(dirname "$JOBS_LAUNCHER")"; then
		err "$(dirname "$JOBS_LAUNCHER") is inside a group- or world-writable tree -- JOBS_LAUNCHER must sit where only root can write."
	fi
	## my-fda creates the launcher, so JOBS_LAUNCHER names one of its own --
	## a path from an older my-tm, which built its own, is stopped here
	if [ "$JOBS_RUN_WITH_FULL_DISK_ACCESS" = "1" ] && ! launcher_name "$JOBS_LAUNCHER" >/dev/null; then
		err "JOBS_LAUNCHER=$JOBS_LAUNCHER is not a my-fda launcher -- my-fda creates it as /Library/PrivilegedHelperTools/my-fda-my-tm, the default: set that, or drop the line"
	fi

	[ "$_go" = "1" ] || return 0

	## 1. directories
	for _d in "$CACHE_DIR" "$MOUNT_ROOT" "$CACHE_DIR/index" "$LOG_DIR_ROOT"; do
		need_dir "$_d" || err "cannot create $_d"
	done
	## $MOUNT_ROOT is INSIDE $CACHE_DIR and holds MOUNTED snapshots, so a -R
	## here descends into every one of them: they are read-only, so it fails
	## once per file, and it walks a whole backup to do it. The directory is
	## the boundary -- own what my-tm WRITES, never descend into what it
	## MOUNTS. $MOUNT_ROOT is a plain directory itself, so it is named here.
	run_traced find "$CACHE_DIR" -path "$MOUNT_ROOT" -prune -o \
		-exec chown "root:$_group" {} + || warn "chown failed under $CACHE_DIR"
	run_traced chown "root:$_group" "$MOUNT_ROOT" || warn "chown failed on $MOUNT_ROOT"
	run_traced chmod "$CACHE_MODE" "$CACHE_DIR" "$MOUNT_ROOT" || warn "chmod failed"
	why "root writes, the group reads, others see nothing -- the daemons act on what is in here"

	## Time Machine must not back up my-tm's own tree: $MOUNT_ROOT holds mounted
	## snapshots -- a backup inside the backup -- and placeholders $MAINT_JOB
	## rewrites every MAINT_INTERVAL, while the rest is derived data my-tm
	## rebuilds. Seen on horse: backupd walking mount/local/... while the entries
	## vanished under it ("Failed to read sticky exclusion extended attribute").
	if run_traced tmutil addexclusion -p "$CACHE_DIR"; then
		msg "excluded $CACHE_DIR from Time Machine backups"
	else
		warn "could not exclude $CACHE_DIR from Time Machine -- run: tmutil addexclusion -p $CACHE_DIR"
	fi

	## 2. the firmlink
	if [ -f "$_synth" ] && grep -qE "^${_fl}[[:space:]]" "$_synth"; then
		_have=$(awk -v f="$_fl" '$1 == f {print $2; exit}' "$_synth")
		if [ "$_have" = "$_target" ]; then
			minor "$_synth already has the $FIRMLINK entry"
		else
			warn "$_synth already maps $_fl to '$_have', not '$_target' -- left untouched"
		fi
	else
		{
			[ -f "$_synth" ] && cat "$_synth"
			printf '%s\n' "$SYNTH_COMMENT"
			printf '%s\t%s\n' "$_fl" "$_target"
		} | atomic_write "$_synth" || err "cannot write $_synth"
		msg "added the $FIRMLINK entry to $_synth"
		minor "synthetic entries only appear after a reboot; until then my-tm uses $MOUNT_ROOT"
	fi

	## 3. the launcher, when the jobs are to run with Full Disk Access
	job_program_install
	## before the jobs are loaded: one that starts at once must find its rule
	snitch_write

	## 4. the /tm README + jobs
	## The browse tree is NOT built here. Building it reads every store, and
	## on a fresh install nothing is cached, so a sparsebundle on a share has
	## to be attached -- minutes of waiting, for a tree $MAINT_JOB builds on
	## its first run and that is only reachable as $FIRMLINK after the reboot.
	tm_write_readme
	write_job "$MAINT_JOB" "${MAINT_INTERVAL}s" --maintenance
	if [ -n "$HEALTH_INTERVAL" ] && [ "$HEALTH_INTERVAL" != "0" ] && [ "$HEALTH_INTERVAL" != "false" ]; then
		_hi=$(parse_interval "$HEALTH_INTERVAL") || _hi=86400
		write_job "$HEALTH_JOB" "${_hi}s" health
	else
		minor "HEALTH_INTERVAL is empty -- no health daemon installed"
	fi
	## one job per SET that has a schedule; the Time Machine set keeps the
	## label it has always had, so no installed job is renamed
	for _in_bs in $(backup_sets_all); do
		_in_sched=$(backup_param "$_in_bs" BACKUP_SCHEDULE)
		if [ -n "$_in_sched" ]; then
			write_job "$(backup_job_label "$_in_bs")" "$_in_sched" backup "$_in_bs"
		else
			minor "backup set $_in_bs has no BACKUP_SCHEDULE -- no job installed for it"
		fi
	done
	note "the $FIRMLINK tree is built by $MAINT_JOB on its first run -- to build it now: $US refresh"

	## 5. the config -- copied only where a plain run would otherwise find none
	install_config "$(printf '%s' "$CONFIG_SOURCED" | awk '{print $NF}')"

	## 6. completion, for the human who ran sudo -- never root's home
	write_completion_file

	## every configured ssh host, too
	_rem=$(locations_all | awk -F'\t' '$2 ~ /:/ {print $2}')
	if [ -n "$_rem" ]; then
		while IFS= read -r _t; do
			[ -n "$_t" ] || continue
			install_remote "$(remote_host "$_t")" "$_go"
		done <<_EOF
$_rem
_EOF
	fi
	msg "installed"
	note "nothing is indexed by default -- the table below says which locations are"
	cmd_status
	return 0
}

install_remote() {
	_h="$1"; _go="$2"
	_loc=$(locations_all | awk -F'\t' -v h="$_h" '$2 ~ ("^" h ":") && !f {print $1; f = 1}')
	## Decide WHERE before saying anything. The first line of this output used
	## to announce a target, explain why that target, and then do something else
	## entirely -- because it was printed before looking for a my-tm already on
	## the host. One decision, then one line about it. Looking costs one ssh
	## round trip even on a dry run, which is the point: a plan naming the
	## wrong directory is worse than no plan.
	##
	## Already on that host? Then use it and copy nothing. A second copy SHADOWS
	## the one the host keeps current itself: on ada, a copy put in
	## /LINKS/local/sbin made the farm link /LINKS/sbin/my-tm point at it instead
	## of the site's /LINKS/global/sbin/my-tm, so no later promotion reached ada.
	_ir_found=$(remote_find_my_tm "$_h")
	_idir=$(loc_install_dir "${_loc:-}")
	if [ -n "$_ir_found" ]; then
		_idir=$(dirname "$_ir_found")
		msg "remote install on $_h -- using the my-tm already there: $_ir_found"
	elif [ -n "$_idir" ]; then
		msg "remote install on $_h -> $_idir/my-tm"
		## A recorded directory wins over REMOTE_INSTALL_DIR_DEFAULT, which is
		## right, but then the setting has no effect -- say so when they differ,
		## or the setting looks ignored with the reason in a file nobody edits.
		if [ -n "${REMOTE_INSTALL_DIR_DEFAULT:-}" ] &&
		   [ "$_idir" != "$REMOTE_INSTALL_DIR_DEFAULT" ]; then
			minor "recorded for '${_loc:-}' in $(locations_file), so REMOTE_INSTALL_DIR_DEFAULT ($REMOTE_INSTALL_DIR_DEFAULT) does not apply"
			why "$US --uninstall $_h clears the recorded directory"
		fi
	else
		_idir="${REMOTE_INSTALL_DIR_DEFAULT:-/usr/local/sbin}"
		msg "remote install on $_h -> $_idir/my-tm"
	fi
	if [ "$_go" != "1" ]; then
		minor "dry run -- add the word go"
		return 0
	fi
	if [ -z "$_ir_found" ]; then
		run_traced scp_attended "$(abs_path "$0")" "$_h:$_idir/my-tm" || { warn "$_h: copy failed"; return 1; }
	fi
	_ir_ok=1
	# shellcheck disable=SC2029  # building the remote command line here is the point
	## chmod only a copy we just put there; a found one keeps the host's modes
	if [ -n "$_ir_found" ]; then _ir_cmd="$_idir/my-tm --install go"
	else _ir_cmd="chmod 0755 $_idir/my-tm && $_idir/my-tm --install go"; fi
	run_traced ssh_attended "$_h" "$_ir_cmd" || {
		## The remote's output has streamed straight through, so anything it
		## printed reads as though it came from HERE -- and a path like
		## the site's config path exists on both machines, so there is nothing
		## in it to say otherwise. Name the host that spoke.
		warn "$_h: remote --install failed -- any message above it is ${_h}'s my-tm, about ${_h}'s configuration"
		_ir_ok=0
	}
	## Record WHERE it is, so later commands find it instead of reporting a
	## perfectly well installed host as not installed -- but ONLY when
	## it really installed. The recorded directory is a CLAIM that my-tm is set
	## up there, and every later command acts on it.
	if [ "$_ir_ok" = "1" ] && [ -n "${_loc:-}" ] && [ "$(loc_install_dir "$_loc")" != "$_idir" ]; then
		locations_writable "--install $_h"
		loc_set_field "$_loc" 3 "$_idir" &&
			minor "recorded $_idir for '$_loc' in $(locations_file)"
	fi
	[ "$_ir_ok" = "1" ] || return 1
	return 0
}

## The first my-tm REMOTE_MY_TM_PATHS finds on a host, or nothing. One ssh
## round trip for the whole list. -x follows a symlink, which is what a farm
## link like /LINKS/sbin/my-tm needs.
remote_find_my_tm() {           # <host>
	# shellcheck disable=SC2029  # the list is expanded HERE, on purpose
	ssh_batch "$1" \
		"for p in ${REMOTE_MY_TM_PATHS:-}; do [ -x \"\$p\" ] && { printf '%s\\n' \"\$p\"; exit 0; }; done; exit 1" \
		2>/dev/null
}

## The reverse: my-tm's own --uninstall on the host, then the binary itself.
uninstall_remote() {
	_ur_h="$1"; _ur_go="$2"
	_ur_loc=$(locations_all | awk -F'\t' -v h="$_ur_h" '$2 ~ ("^" h ":") && !f {print $1; f = 1}')
	_ur_dir=$(loc_install_dir "${_ur_loc:-}")
	[ -n "$_ur_dir" ] || _ur_dir="${REMOTE_INSTALL_DIR_DEFAULT:-/usr/local/sbin}"
	msg "remote uninstall on $_ur_h -> $_ur_dir/my-tm"
	if [ "$_ur_go" != "1" ]; then
		minor "dry run -- add the word go"
		return 0
	fi
	# shellcheck disable=SC2029  # building the remote command line here is the point
	## Remove the binary only when it is one --install itself copied in, i.e.
	## it lives in REMOTE_INSTALL_DIR_DEFAULT. One found on the host belongs to
	## that host -- removing /LINKS/sbin/my-tm would break its own farm link.
	if [ "$_ur_dir" = "${REMOTE_INSTALL_DIR_DEFAULT:-/usr/local/sbin}" ]; then
		_ur_cmd="$_ur_dir/my-tm --uninstall go; rm -f $_ur_dir/my-tm"
	else
		_ur_cmd="$_ur_dir/my-tm --uninstall go"
		minor "leaving $_ur_dir/my-tm in place -- it is $_ur_h's own, not one --install copied"
	fi
	run_traced ssh_attended "$_ur_h" "$_ur_cmd" ||
		warn "$_ur_h: remote --uninstall failed -- any message above it is ${_ur_h}'s my-tm"
	if [ -n "${_ur_loc:-}" ] && [ -n "$(loc_install_dir "$_ur_loc")" ]; then
		locations_writable "--uninstall $_ur_h"
		loc_set_field "$_ur_loc" 3 "" &&
			minor "'$_ur_loc' no longer has my-tm on $_ur_h -- $US --install $_ur_h sets it up again"
	fi
	return 0
}

cmd_uninstall() {
	_go=0; _host=""
	for _a in "$@"; do
		case "$_a" in
			go) _go=1 ;;
			*) _host="$_a" ;;
		esac
	done
	## <SSH-HOST> does that host and nothing local -- the mirror of --install
	if [ -n "$_host" ]; then
		uninstall_remote "$_host" "$_go"
		return $?
	fi
	require_root "--uninstall"
	_synth="/etc/synthetic.conf"
	_fl="${FIRMLINK#/}"

	msg "my-tm --uninstall$([ "$_go" = "1" ] || printf ' (dry run -- add the word go to do it)')"
	minor "jobs:      $MAINT_JOB $HEALTH_JOB $(backup_jobs_all | tr '\n' ' ')"
	minor "unmounts:  everything under $MOUNT_ROOT"
	minor "$_synth:   the comment + entry pair for $FIRMLINK"
	minor "keeps:     $CACHE_DIR (asked about separately -- the index is expensive)"
	minor "exclusion: $CACHE_DIR goes back into Time Machine's backups"
	[ -e "$JOBS_LAUNCHER" ] &&
		minor "launcher:  $JOBS_LAUNCHER and its Full Disk Access grant, by $FDA_CMD destroy"
	[ "$_go" = "1" ] || return 0

	[ -e "$JOBS_LAUNCHER" ] && launcher_uninstall "$JOBS_LAUNCHER"

	for _j in "$MAINT_JOB" "$HEALTH_JOB" $(backup_jobs_all); do
		_pl="$JOBS_DIR/$_j.plist"
		[ -f "$_pl" ] || continue
		run_traced launchctl unload "$_pl" >/dev/null 2>&1
		run_traced rm -f "$_pl"
		msg "removed job $_j"
	done

	_records=$(mounts_read_all)
	if [ -n "$_records" ]; then
		printf '%s\n' "$_records" | awk -F'\t' '{print $3}' | while IFS= read -r _mp; do
			[ -n "$_mp" ] || continue
			snap_umount "$_mp" 1 >/dev/null 2>&1
		done
	fi

	## remove exactly the pair we added, so a diff before/after is empty
	if [ -f "$_synth" ]; then
		awk -v c="$SYNTH_COMMENT" -v f="$_fl" '
			$0 == c { skip = 1; next }
			$1 == f { skip = 0; next }
			{ print }
		' "$_synth" | atomic_write "$_synth" && msg "cleaned $_synth"
		minor "$FIRMLINK itself disappears at the next reboot"
	fi

	run_traced tmutil removeexclusion -p "$CACHE_DIR" >/dev/null 2>&1 &&
		msg "removed the Time Machine exclusion for $CACHE_DIR"

	printf 'delete %s too? the index is expensive to rebuild [y/N] ' "$CACHE_DIR"
	read -r _ans
	case "$_ans" in
		y|Y) run_traced rm -rf "$CACHE_DIR"; msg "removed $CACHE_DIR" ;;
		*) minor "kept $CACHE_DIR" ;;
	esac
	return 0
}

#############################################################################
## --maintenance   (what the LaunchDaemon runs: sweep, refresh, local snaps)
#############################################################################

## Rebuild the /tm tree of each location whose backups changed since the last
## run, and re-read THAT location's snapshot table only. The loop's variables
## carry their own prefix: snap_names and tm_refresh_loc use _h and _t.
maint_refresh_trees() {
	_mrt_locs=$(locations_all | awk -F'\t' '{print $1}')
	while IFS= read -r _mrt_h; do
		[ -n "$_mrt_h" ] || continue
		loc_ready "$_mrt_h" || continue
		_mrt_t=$(loc_target "$_mrt_h")
		_mrt_stamp="$(cache_write_dir)/.manifest.$_mrt_h"
		_mrt_m=0
		[ "$_mrt_t" != "local" ] && [ -f "$_mrt_t/backup_manifest.plist" ] &&
			_mrt_m=$(stat -f '%m' "$_mrt_t/backup_manifest.plist" 2>/dev/null || echo 0)
		## local has no manifest: its stamp is the set of local snapshots, which
		## changes only when one is taken or purged
		[ "$_mrt_t" = "local" ] &&
			_mrt_m=$(snap_names local | cksum | awk '{print $1 "." $2}')
		_mrt_old=0
		[ -f "$_mrt_stamp" ] && _mrt_old=$(cat "$_mrt_stamp" 2>/dev/null || echo 0)
		if [ "$_mrt_m" != "$_mrt_old" ]; then
			dbg "maintenance: $_mrt_h changed ($_mrt_old -> $_mrt_m), refreshing"
			snapshots_cache_drop "$_mrt_h"
			snapshots_get "$_mrt_h" >/dev/null
			tm_refresh_loc "$_mrt_h"
			printf '%s\n' "$_mrt_m" >"$_mrt_stamp" 2>/dev/null || true
		fi
	done <<_EOF
$_mrt_locs
_EOF
	return 0
}

cmd_maintenance() {
	BACKGROUND_JOB=1
	images_adopt_orphans
	dbg "maintenance: usage samples"
	for _uh in $(locations_all | awk -F'\t' '{print $1}'); do
		usage_sample "$_uh"
	done
	dbg "maintenance: sweep"
	sweep
	dbg "maintenance: /tm refresh"
	maint_refresh_trees
	## a finished backup is the trigger; index_is_due decides for each location
	## whether there is anything new and whether now is the moment
	for _mi in $(locations_all | awk -F'\t' '{print $1}'); do
		( index_is_due "$_mi" ) || continue
		dbg "maintenance: $_mi has a backup its index has not seen"
		cmd_index "$_mi"
	done
	if [ -n "$FS_SNAP_INTERVAL" ]; then
		_iv=$(parse_interval "$FS_SNAP_INTERVAL") || _iv=""
		if [ -n "$_iv" ]; then
			_last=$(tmutil listlocalsnapshots /System/Volumes/Data 2>/dev/null |
				sed -nE 's/^com\.apple\.TimeMachine\.([0-9-]+)\.local$/\1/p' | sort | tail -n 1)
			_due=1
			if [ -n "$_last" ]; then
				_le=$(ts_to_epoch "$_last")
				[ -n "$_le" ] && [ $(( $(now_epoch) - _le )) -lt "$_iv" ] && _due=0
			fi
			if [ "$_due" = "1" ]; then
				dbg "maintenance: a local snapshot is due"
				cmd_fs_snap
			fi
			fs_snap_trim
		fi
	fi
	return 0
}

#############################################################################
## COMPLETION
#############################################################################

## Every --option --help names, one per line: the completion offers exactly
## these, and the suite holds the two lists to each other.
help_options() {
	usage | LC_ALL=C awk '/^  -/ {
		f = $0; sub(/^  /, "", f)
		if (match(f, /   +[^ ]/)) f = substr(f, 1, RSTART - 1)
		while (match(f, /--[a-z][a-z-]*/)) { print substr(f, RSTART, RLENGTH); f = substr(f, RSTART + RLENGTH) }
	}' | LC_ALL=C sort -u
}

## A word that starts with "-" is a command or an option; any other word is a
## <LOCATION>, an <ID> or a <PATH> -- in any position, since `my-tm <PATH>
## [<LOCATION>]` and `my-tm <ID> <PATH>` both take them bare -- so it
## completes to a handle or a file.
completion_zsh() {
	cat <<'_EOF'
#compdef my-tm
_my-tm() {
  local -a cmds opts
  cmds=(
    'status:status of every backup location'
    'ls:snapshot table'
    'lookup:every version of a path'
    'find:search the history by name'
    'show:one snapshot'
    'mount:expose a snapshot (needs a TTL)'
    'umount:release a mount'
    'open:open a version'
    'cat:write a version to stdout'
    'cp:copy a version out'
    'diff:what changed since then'
    'index:build the name index'
    'no-index:stop indexing a location, keep its index'
    'rm-index:stop indexing a location and delete its index'
    'verify:re-check stored checksums'
    'fs-snap:take a filesystem snapshot of this Mac now'
    'health:run the health checks'
    'rm:delete snapshots'
    'thin:apply a retention policy'
    'backup:run a backup now'
    'stop:stop the backup that is running'
    'trigger:ask the backup job to run now'
    'add:register a location'
    'forget:forget a location'
    'refresh:rebuild caches and the tree'
  )
  opts=(
    '--eject:with backup: eject the disk after it'
    '--no-eject:with backup: leave the disk mounted'
    '--install:set up dirs, firmlink, daemons'
    '--uninstall:undo --install'
    '--setup:configure Time Machine itself'
    '--create-config:print the default config'
    '--config:use a specific config file'
    '--completion:print the completion script'
    '--source:use this location only'
    '--all:no limits'
    '--limit:stop after N rows'
    '--json:machine-readable output'
    '--cached:answer from what is known, open nothing'
    '--force:overwrite / force a busy unmount'
    '--verbose:echo each command before it runs'
    '--debug:diagnostics'
    '--deepdebug:diagnostics and shell tracing'
    '--run-tests:run the built-in tests'
    '--version:the exact build'
    '--help:this'
  )
  if [[ $PREFIX == -* ]]; then
    _describe 'option' opts
  else
    (( CURRENT == 2 )) && _describe 'command' cmds
    _alternative "handles:location:($(my-tm --completion --handles 2>/dev/null))" 'files:path:_files'
  fi
}
_my-tm "$@"
_EOF
}

completion_bash() {
	cat <<'_EOF'
_my_tm() {
  local cur="${COMP_WORDS[COMP_CWORD]}"
  local cmds="status ls lookup find show mount umount open cat
    cp diff index no-index rm-index verify fs-snap
    health rm thin backup --eject --no-eject
    --install --uninstall --setup add forget refresh
    --create-config --config --completion --source --all --limit --json
    --cached --force --verbose --debug --deepdebug
    --run-tests --version --help"
  if [[ "$cur" == -* ]]; then
    COMPREPLY=( $(compgen -W "$cmds" -- "$cur") )
  else
    COMPREPLY=( $(compgen -W "$(my-tm --completion --handles 2>/dev/null)" -- "$cur") $(compgen -f -- "$cur") )
  fi
}
complete -F _my_tm my-tm
_EOF
}

## written on every ordinary run, but only when the content actually differs
write_completion_file() {
	_home=$(invoking_home)
	[ -n "$_home" ] && [ -d "$_home" ] || return 0
	_dir="$_home/.zsh/completions"
	_f="$_dir/_my-tm"
	_new=$(completion_zsh)
	if [ -f "$_f" ] && [ "$(cat "$_f" 2>/dev/null)" = "$_new" ]; then
		dbg "completion is current: $_f"
		return 0
	fi
	need_dir "$_dir" || return 0
	printf '%s\n' "$_new" >"$_f" 2>/dev/null || return 0
	## under sudo this must belong to the human, not to root
	_u=$(invoking_user)
	[ "$_u" != "$(id -un)" ] && chown "$_u" "$_f" "$_dir" 2>/dev/null
	dbg "wrote completion: $_f"
	return 0
}

cmd_completion() {
	case "${1:-zsh}" in
		--handles) locations_all | awk -F'\t' '{print $1}' | tr '\n' ' ' ;;
		bash) completion_bash ;;
		*) completion_zsh ;;
	esac
	return 0
}

#############################################################################
## USAGE
#############################################################################

usage() {
	cat <<_EOF
usage: $US [OPTIONS] [<LOCATION>|<ID>] [<PATH>|<GLOB>]

A <LOCATION> is one Time Machine backup store, named either by its path or by
the short handle you gave it with \`add\`; a store named by PATH is READ, never
attached -- attaching takes minutes, and \`refresh\`, \`index\`, \`mount\` and
\`verify\` are the commands that open one. An <ID> is a 6-char name for one
snapshot inside one location. An action is a VERB; everything with -- is an
option.
A bare \`$US\` runs \$DEFAULT_CMD (default status).

  $US                          status of all backup locations
  $US <LOCATION>               list its snapshots                     (= ls)
  $US <ID>                     show one snapshot                    (= show)
  $US <PATH> [<LOCATION>]      every version of it [in <LOCATION>]  (= lookup)
  $US '<GLOB>'                 search the history by name           (= find)
  $US <ID> <PATH>              that file, in that snapshot
  The two bare words may come in either order.

INSPECT
  status  [<LOCATION>]           one line per location: snapshots, span, space,
                                 index state; all locations if omitted
  ls      [<LOCATION>]           snapshot table: when, how much each backup
                                 added, restore size, exclusive size*;
                                 every location if omitted
  lookup  <PATH> [<LOCATION>]    the distinct versions of PATH and where they
                                 are; searches the locations backing up PATH's
                                 volume if <LOCATION> is omitted, --all for every
                                 known location
  find    [<ID>] '<GLOB>' [<LOCATION>]
                                 without <ID>: search the name index over the
                                 whole history -> paths + version counts
                                 with <ID>:    walk that one snapshot live, no
                                 index needed (slow)
                                 <LOCATION> limits it; all locations if omitted
  show    <ID> [<PATH>]          one snapshot; with <PATH>, just that file in it

USE
  mount   <ID>|<LOCATION>|--all <TTL> [<PATH>]
                                 expose it and print the mountpoint. <TTL> is
                                 MANDATORY -- how long you need it: 7m / 4h /
                                 5h3m / 2d. <PATH> is where to put it: relative
                                 goes under $FIRMLINK, absolute is used as given;
                                 under $FIRMLINK if omitted. A location alone
                                 means its newest snapshot; --all means each of
                                 them. See \`$US mount --help\`
  umount [-f] <ID>|<LOCATION>|--all
                                 release it early (they expire on their own).
                                 If something still has files open, prints what
                                 is holding it and refuses; -f unmounts anyway
  open    <ID> <PATH>            open that version (prints the command first).
                                 From an ssh location it is fetched to a temp
                                 directory of its own and KEPT -- path printed
  cat     <ID> <PATH>            write that version to stdout
  cp [-f] <ID> <PATH> [<DEST>]   copy it out; <DEST> defaults to \$PWD under the
                                 original name. Refuses to overwrite without -f
  diff    <ID> [<PATH>]          what changed between then and now; the whole
                                 snapshot if <PATH> is omitted (slow, warns first)
  ...or just browse:             ls $FIRMLINK/<LOCATION>/<SNAPSHOT>/

MAINTAIN
  index   [<LOCATION>|<ID>...] [--all]
                                 build the name index \`find\` uses, and record
                                 each snapshot's exclusive size* on the same
                                 pass. NOTHING is indexed until you say so:
                                 naming a <LOCATION> opts it in for good (needs
                                 root -- the location list is shared), and
                                 without arguments it indexes the locations
                                 already opted in. AUTO_INDEX_TM_BACKUP_DISKS=1
                                 opts in this Mac's backup disks instead.
                                 With --all: every snapshot -- an overnight
                                 job, warns first, and waits while a Time
                                 Machine backup runs rather than blocking its
                                 thinning (Ctrl-C is safe). The index is
                                 expensive, so
                                 it exists once, shared: only root builds it
                                 (anyone else is told the command). Caches
                                 are cheap: each user keeps their own
  no-index <LOCATION>...         stop indexing it; the index it has is kept and
                                 still answers \`find\`
  rm-index <LOCATION>...         stop indexing it and delete its index
  verify  <ID> [<PATH>...]       re-check the checksums stored at backup time;
                                 the whole snapshot if no <PATH> given
  fs-snap                        take a filesystem snapshot of this Mac
                                 now: an APFS local snapshot, on the boot
                                 volume, not on a backup disk. Metadata
                                 only, and PURGEABLE -- macOS deletes it
                                 under pressure.
                                 [daemon: taken every FS_SNAP_INTERVAL]
  health  [<LOCATION>]           run the health checks, exit non-zero on the
                                 worst; all configured locations if omitted.
                                 [daemon: run every HEALTH_INTERVAL]

MAINTAIN -- these need root + Full Disk Access
  rm      <ID>... go             delete snapshot(s). NOT undoable, no trash
  thin    [<LOCATION>] ["<POLICY>"] go
                                 delete the snapshots a retention policy does
                                 not keep; every location and the configured
                                 policy if omitted. Dry-run unless you type \`go\`
  backup  [<SET>] [--eject|--no-eject]
                                 run a backup now and wait for it, then do what
                                 POST_BACKUP says with the disk: none | unmount
                                 | eject -- unless the no-eject list covers it.
                                 [daemon: one job per set, on its BACKUP_SCHEDULE]
  stop    [<SET>]                stop the backup that is running
  trigger [<SET>]                ask that set's job to run one, and return at
                                 once -- it outlives this process, so this is
                                 what a script or another machine asks for.
                                 Asks nothing while the set's last finished
                                 backup is younger than TRIGGER_MIN_AGE

  A <SET> is one named backup: what runs it, what it backs up to, when,
  what is done with the disk afterwards, and the commands to run around
  it. \`timemachine\` is always one and is what you get when no <SET> is
  named. BACKUP_SETS adds more, and set_backup_parameters in the config
  gives each one its own values -- see --create-config.

  Its ENGINE is what actually runs it:
    timemachine  tmutil startbackup --block, onto BACKUP_TARGET (the
                 destination volume; empty asks tmutil destinationinfo)
    ccc          Carbon Copy Cloner, \`CCC_CLI --start --watch\`, onto
                 BACKUP_TARGET written as <task>@<volume>

INSTALL & SET UP
  --install [<SSH-HOST>] [go] | --uninstall [<SSH-HOST>] [go]
                                 initial setup: dirs, $FIRMLINK firmlink, daemons.
                                 Without \`go\` it only prints what it would do,
                                 every host listed. Needs root + Full Disk
                                 Access locally and on each configured ssh host;
                                 <SSH-HOST> does just that one, all if omitted.
                                 The jobs get Full Disk Access only with
                                 JOBS_RUN_WITH_FULL_DISK_ACCESS=1 -- through the
                                 launcher my-fda creates, granted by my-fda add.
                                 A command says so where that
                                 changed what it did. With LITTLE_SNITCH it
                                 also allows, in Little Snitch, any program
                                 via ssh to any host on each ssh location's
                                 port (from ssh -G), owner system -- nobody
                                 answers an alert for a job. With MY_LOAD each
                                 job runs my-tm --cpu-budget: it waits in
                                 my-load's CPU budget first, at priority 9
  --setup                      interactive setup of Time Machine itself --
                                 destinations, exclusions, quota.
                                 See \`--setup --help\` for the flags to do it
                                 from a script instead
  add <FOLDER> [<HANDLE>]        register a location; <HANDLE> defaults to a
                                 slug of the volume name
  forget <HANDLE>                forget a location; no backup is touched
                                 (deleting snapshots is \`rm <ID> go\`)
  refresh [<LOCATION>]           rebuild caches and the $FIRMLINK tree; all if omitted
  --create-config [<FILE>]       print the default config, or write it to <FILE>
  --config <FILE>                use this config instead of the search order
  --completion [zsh|bash]        print the completion script
  --run-tests [<FILTER>]         run the built-in tests: the plan '1..N' first,
                                 then one 'ok K - name' line per test; only the
                                 tests whose name contains <FILTER>, if given.
                                 They run in parallel BLOCKS, one process each
                                 (3m17s -> 34s); MY_TM_TESTS_JOBS sets how many,
                                 1 runs them one after another.
                                 Add --with-snapshots to take a real local snapshot
                                 --list prints the run list, '<title> TAB
                                 <function>' per test, and runs nothing;
                                 --titles <FILE> runs exactly the tests FILE
                                 names, one title per line (my-rollout's commit
                                 gate), and a title no test has fails the run
  --version | --help

  ADDED is what a backup WROTE, not what deleting it would free: macOS exposes
  no per-snapshot exclusive size for an APFS Time Machine store, so no column
  here can honestly claim one. See the README.

OPTIONS
  -S|--source <FOLDER>   use this location only, skip autodetect
  -A|--all               no limits: all locations / all rows / all snapshots
  -L|--limit <N>         stop after N rows
  -J|--json              machine-readable output
  --cached               ls answers from what is already known, and opens
                         nothing: no mount, no attach, no scan. What a status on
                         another Mac asks, so its "instant" costs nothing here
  --eject|--no-eject [<NAME>...]
                         with \`backup\`: which disks are parked afterwards.
                         --no-eject adds the names that follow it to the
                         no-eject list, --eject takes them off; bare, they
                         mean every set and none at all. A <NAME> is a
                         backup set or an engine, and \`all\` is every set.
                         Persists, the unattended run included
  -f|--force             overwrite an existing destination (cp),
                         force a busy unmount (umount)
  -V|--verbose           echo each tmutil / mount_apfs / find command before it runs
  -D|--debug [<PATH>]    diagnostics: which ladder rung fired, cache hits,
                         resolved snapshot paths   (implies -V)
  -DD|--deepdebug [<PATH>]  everything above plus shell tracing (set -x)

Quote globs:  $US 'invoice*.pdf'   (else the shell expands it first).
_EOF
	return 0
}

usage_mount() {
	cat <<_EOF
usage: $US mount [OPTIONS] <ID>|<LOCATION>|--all <TTL> [<PATH>] parameters.

<TTL> is mandatory because a mounted snapshot CANNOT BE DELETED: while it is
held, Time Machine's thinning silently fails against it, and on the startup
disk macOS cannot purge local snapshots to free space.
Give the shortest time you really need: 7m / 4h / 5h3m / 2d.
A quarter of your backup interval is the sane ceiling; my-tm warns past it and
continues -- it is your disk.
_EOF
	return 0
}

#############################################################################
## THE DISPATCH LADDER
##   Anything starting with - is a command or an option; every bare word is
##   data, classified here.  -V prints which rung fired.
#############################################################################

## which rung fired is -V material: it is the answer to "why did my-tm do THAT
## with my word?", which is exactly what someone reaches for -V to find out.
rung() {
	[ "$VRB" = "1" ] || return 0
	printf '    > %s\n' "$*" >&2
	return 0
}

## classify_one <word> -> "id|loc|glob|path <TAB> value"
## The registered handle nearest a word that is not one, if it is near enough
## to be a slip of the finger: at most two edits, and fewer than the word is
## long -- "hore" is "horse", "x" is nobody.
loc_nearest() {                 # <word>
	locations_all | LC_ALL=C awk -F'\t' -v w="$1" '
		function lev(a, b,    i, j, la, lb, c, d, x) {
			la = length(a); lb = length(b)
			for (j = 0; j <= lb; j++) d[0, j] = j
			for (i = 1; i <= la; i++) {
				d[i, 0] = i
				for (j = 1; j <= lb; j++) {
					c = (substr(a, i, 1) == substr(b, j, 1)) ? 0 : 1
					x = d[i-1, j] + 1
					if (d[i, j-1] + 1 < x) x = d[i, j-1] + 1
					if (d[i-1, j-1] + c < x) x = d[i-1, j-1] + c
					d[i, j] = x
				}
			}
			return d[la, lb]
		}
		$1 != "" { e = lev(w, $1); if (best == "" || e < best) { best = e; h = $1 } }
		END { if (best != "" && best <= 2 && best < length(w)) print h }'
}

## One wording for a location that does not exist, wherever it is asked --
## with the handle that was probably meant, when there is one.
no_such_location() {            # <word>
	_nsl=$(loc_nearest "$1")
	if [ -n "$_nsl" ]; then
		printf "'%s': no such location -- did you mean '%s'? (%s status lists them)" "$1" "$_nsl" "$US"
	else
		printf "'%s': no such location (%s status lists them)" "$1" "$US"
	fi
}

## A command typed without its dashes. Asked only of a word nothing else
## claimed -- a snapshot ID or a location keeps its meaning, so a store named
## "health" is still listed by `my-tm health`.
## Every command my-tm takes, as a VERB -- the standard's shape (actions are
## verbs, modifiers are flags). ONE owner: the dispatch, the bare-word ladder
## and the completion ask this instead of each keeping a list. Admin stays on
## flags (--install, --setup, --create-config, --config, --completion,
## --run-tests, --version, --help), and so do the modifiers.
COMMANDS="status ls lookup find show mount umount open cat cp diff
index no-index rm-index verify fs-snap health rm thin backup trigger stop
add forget refresh"

## Is this word one of them? Exact match only: a near-miss is answered
## elsewhere rather than guessed at here.
is_command() {
	case " $(printf '%s' "$COMMANDS" | tr '\n' ' ') " in
		*" ${1:-} "*) return 0 ;;
	esac
	return 1
}

## Words that are NOT commands but evidently mean one. my-tm has ONE spelling
## per command, so these are ANSWERED by name rather than run: an alias that
## works silently is invisible -- it is in neither --help nor the completion,
## so it only ever helps someone who already guessed it, while a second
## vocabulary costs every reader of the help. The answer costs one keypress,
## once, and then the right word is the one that comes to mind.
command_near_miss() {           # <word> -> <the command it means>
	case "$1" in
		list)                      printf 'ls\n' ;;
		search)                    printf 'find\n' ;;
		local-snap|local-snapshot) printf 'fs-snap\n' ;;
		*) return 1 ;;
	esac
	return 0
}

## Is this word already something -- a snapshot ID or a location -- and so NOT
## to be read as a command?
word_is_claimed() {
	{ is_id_word "$1" && resolve_id "$1" >/dev/null 2>&1; } && return 0
	loc_resolve "$1" >/dev/null 2>&1
}

classify_one() {
	_w="$1"
	if is_id_word "$_w" && resolve_id "$_w" >/dev/null 2>&1; then
		rung "ladder rung 1: '$_w' is a snapshot ID"
		printf 'id\t%s\n' "$_w"; return 0
	fi
	## registered or detected only: a bare path that is not a location stays a
	## path to look up, so no ad-hoc store here
	if _wl=$(loc_resolve "$_w"); then
		rung "ladder rung 2: '$_w' is a location handle"
		printf 'loc\t%s\n' "$_wl"; return 0
	fi
	case "$_w" in
		/*)
			_h=$(locations_all | awk -F'\t' -v p="$_w" \
				'$2 != "local" && index(p, $2) == 1 && !f {print $1; f = 1}')
			## a store only named by path this run is not a backup disk here either
			[ -n "$_h" ] && loc_is_adhoc "$_h" && _h=""
			if [ -n "$_h" ]; then
				rung "ladder rung 3: '$_w' is inside backup disk '$_h'"
				printf 'loc\t%s\n' "$_h"; return 0
			fi
			;;
	esac
	case "$_w" in
		*[*?[]*)
			rung "ladder rung 4: '$_w' has a glob character -> a name to search for"
			printf 'glob\t%s\n' "$_w"; return 0
			;;
	esac
	case "$_w" in
		*/*)
			rung "ladder rung 5: '$_w' contains a slash -> a path"
			printf 'path\t%s\n' "$_w"; return 0
			;;
	esac
	if [ -e "$PWD/$_w" ]; then
		rung "ladder rung 5: '$_w' exists in \$PWD -> a path"
		printf 'path\t%s\n' "$_w"; return 0
	fi
	rung "ladder rung 6: '$_w' is a bare name -> search for it"
	printf 'glob\t%s\n' "$_w"
	return 0
}

## the smart form: up to two bare words, in either order
dispatch_bare() {
	## A near miss, in either position: `my-tm list horse` and `my-tm horse
	## list` both evidently mean `ls`. Say so instead of searching the whole
	## history for a file called "list". A word that already means something
	## -- a location, a snapshot ID -- keeps that meaning.
	for _bc in "$1" "${2:-}"; do
		[ -n "$_bc" ] || continue
		word_is_claimed "$_bc" && continue
		_bcm=$(command_near_miss "$_bc") || continue
		err "no \`$_bc\` command -- you mean \`$US $_bcm\`"
	done
	_c1=$(classify_one "$1")
	_t1=$(printf '%s' "$_c1" | awk -F'\t' '{print $1}')
	_v1=$(printf '%s' "$_c1" | awk -F'\t' '{print $2}')
	if [ "$#" -lt 2 ]; then
		case "$_t1" in
			id)   cmd_show "$_v1" ;;
			loc)  cmd_ls "$_v1" ;;
			path) cmd_lookup "$_v1" ;;
			glob) cmd_find "$_v1" ;;
		esac
		return $?
	fi
	_c2=$(classify_one "$2")
	_t2=$(printf '%s' "$_c2" | awk -F'\t' '{print $1}')
	_v2=$(printf '%s' "$_c2" | awk -F'\t' '{print $2}')

	## normalise the order: <ID>/<LOCATION> first, the path/glob second
	case "$_t2" in
		id|loc)
			case "$_t1" in
				path|glob)
					_tmp_t="$_t1"; _tmp_v="$_v1"
					_t1="$_t2"; _v1="$_v2"; _t2="$_tmp_t"; _v2="$_tmp_v"
					;;
			esac
			;;
	esac

	case "$_t1:$_t2" in
		id:path)  cmd_show "$_v1" "$_v2" ;;
		id:glob)  cmd_find "$_v2" "$_v1" ;;
		loc:path) cmd_lookup "$_v2" "$_v1" ;;
		loc:glob) cmd_find "$_v2" "$_v1" ;;
		id:loc|loc:id)
			_hit=$(resolve_id "$_v1" 2>/dev/null)
			_in=$(printf '%s' "$_hit" | awk -F'\t' '{print $1}')
			err "$_v1 is a snapshot of '$_in', not of '$_v2'."
			;;
		*)
			_bh=""
			for _bw in "$1" "$2"; do
				_bn=$(loc_nearest "$_bw")
				[ -n "$_bn" ] && [ "$_bn" != "$_bw" ] && _bh="$_bh -- '$_bw': did you mean '$_bn'?"
			done
			err "cannot make sense of '$1' and '$2' together$_bh See --help" ;;
	esac
	return $?
}

#############################################################################
## MAIN
#############################################################################

main() {
	CMD=""
	case " $* " in
		*" --cpu-budget "*)
			for _a in "$@"; do
				[ "$_a" = "--cpu-budget" ] && continue
				CPU_BUDGET_ARGV="$CPU_BUDGET_ARGV '$(printf '%s' "$_a" | sed "s/'/'\\\\''/g")'"
			done
			;;
	esac
	_n=$#
	_i=0
	while [ "$_i" -lt "$_n" ]; do
		_a="$1"; shift; _i=$(( _i + 1 ))
		case "$_a" in
			-h) usage; exit 0 ;;
			--help)
				if [ "$CMD" = "mount" ]; then usage_mount; exit 0; fi
				CMD="--help"
				;;
			-V|--verbose) VRB=1 ;;
			-DD|--deepdebug)
				DEEPDBG=1
				case "${1:-}" in
					-*|"") : ;;
					*) DBG_PATH="$1"; shift; _i=$(( _i + 1 )) ;;
				esac
				;;
			-D|--debug)
				DBG=1
				case "${1:-}" in
					-*|"") : ;;
					*) DBG_PATH="$1"; shift; _i=$(( _i + 1 )) ;;
				esac
				;;
			-A|--all) OPT_ALL=1 ;;
			--cached) OPT_CACHED=1 ;;
			-J|--json) JSON=1 ;;
			-f|--force) FORCE=1 ;;
			-L|--limit) LIMIT="${1:-}"; shift; _i=$(( _i + 1 )) ;;
			--limit=*) LIMIT="${_a#*=}" ;;
			-S|--source) SRC="${1:-}"; shift; _i=$(( _i + 1 )) ;;
			--source=*) SRC="${_a#*=}" ;;
			--config) CONFIG_FILE="${1:-}"; shift; _i=$(( _i + 1 )) ;;
			--config=*) CONFIG_FILE="${_a#*=}" ;;
			--create-config=*) CMD="--create-config"; set -- "$@" "${_a#*=}" ;;
			--cpu-budget) CPU_BUDGET=1 ;;
			--*)
				if [ -z "$CMD" ]; then CMD="$_a"; else set -- "$@" "$_a"; fi
				;;
			*)
				## a VERB, if it is one and nothing has claimed the slot yet.
				## Exact match, and no ladder here: this runs before the config
				## is loaded, so asking whether the word is a location is not
				## possible yet -- and a location named `status` would be
				## ambiguous however late we asked.
				if [ -z "$CMD" ] && is_command "$_a"; then
					CMD="$_a"
				else
					set -- "$@" "$_a"
				fi
				;;
		esac
	done

	## the implication chain, enforced once
	[ "$DEEPDBG" = "1" ] && DBG=1
	[ "$DBG" = "1" ] && VRB=1
	[ "$DEEPDBG" = "1" ] && { PS4='+ '; set -x; }

	load_config || true
	case "${CMD:-}" in
		--run-tests|--create-config|--help|--version) : ;;
		*) config_refuse_old_names ;;
	esac
	## before anything this run does: the wait comes first
	[ "$CPU_BUDGET" = "1" ] && eval "cpu_budget_enter $CPU_BUDGET_ARGV"

	## Without --install there is no maintenance daemon, so nothing would ever
	## reap a mount leaked by a kill -9. Reconcile and release expired ones on
	## ordinary runs; a mount still inside its TTL is never touched.
	case "${CMD:-}" in
		--run-tests|--maintenance|--sweep|umount) : ;;
		*)
			if [ ! -f "$JOBS_DIR/$MAINT_JOB.plist" ] &&
			   [ -n "$(mounts_read_all)" ]; then
				dbg "no maintenance daemon installed -- sweeping opportunistically"
				sweep >/dev/null 2>&1 || true
			fi
			;;
	esac

	## a mount root we cannot write to is no mount root at all
	_mr=$(mount_root_resolve)
	if [ "$_mr" != "$MOUNT_ROOT" ]; then
		dbg "$MOUNT_ROOT is not writable; mounting under $_mr instead (run --install to share one)"
		MOUNT_ROOT="$_mr"
	fi

	## a bare name given to -D/-DD is a file in the per-user log dir
	case "${DBG_PATH:-}" in
		"") : ;;
		/*) : ;;
		*)  need_dir "$LOG_DIR" && DBG_PATH="$LOG_DIR/$DBG_PATH" ;;
	esac

	## every ordinary run keeps the completion file current (content-compared)
	case "${CMD:-}" in
		--run-tests|--completion) : ;;
		*) write_completion_file ;;
	esac

	if [ -z "$CMD" ] && [ "$#" -eq 0 ]; then
		# shellcheck disable=SC2086  # DEFAULT_CMD may carry parameters on purpose
		set -- $DEFAULT_CMD
		CMD="$1"; shift
	fi

	case "${CMD:-}" in
		"")             dispatch_bare "$@" ;;
		--help)         usage ;;
		status)         cmd_status "$@" ;;
		ls)             cmd_ls "$@" ;;
		lookup)         [ "$#" -ge 1 ] || err "lookup needs a <PATH>"; cmd_lookup "$@" ;;
		find)           [ "$#" -ge 1 ] || err "find needs a <GLOB>"
		                if [ "$#" -ge 2 ]; then cmd_find "$2" "$1"; else cmd_find "$1"; fi ;;
		show)           [ "$#" -ge 1 ] || err "show needs an <ID>"; cmd_show "$@" ;;
		mount)          cmd_mount "$@" ;;
		umount)         cmd_umount "$@" ;;
		open)           [ "$#" -ge 2 ] || err "open needs <ID> <PATH>"; cmd_open "$@" ;;
		cat)            [ "$#" -ge 2 ] || err "cat needs <ID> <PATH>"; cmd_cat "$@" ;;
		cp)             [ "$#" -ge 2 ] || err "cp needs <ID> <PATH> [<DEST>]"; cmd_cp "$@" ;;
		diff)           [ "$#" -ge 1 ] || err "diff needs an <ID>"; cmd_diff "$@" ;;
		index)          cmd_index "$@" ;;
		no-index)       cmd_no_index "$@" ;;
		rm-index)       cmd_rm_index "$@" ;;
		verify)         [ "$#" -ge 1 ] || err "verify needs an <ID>"; cmd_verify "$@" ;;
		fs-snap) cmd_fs_snap ;;
		health)         cmd_health "$@" ;;
		--maintenance)  cmd_maintenance ;;
		--sweep)        sweep ;;
		rm)             cmd_rm "$@" ;;
		thin)           cmd_thin "$@" ;;
		backup)         cmd_backup start "$@" ;;
		stop)           cmd_backup stop "$@" ;;
		trigger)        cmd_trigger "$@" ;;
		--install)      cmd_install "$@" ;;
		--uninstall)    cmd_uninstall "$@" ;;
		--setup)        cmd_setup "$@" ;;
		add)            cmd_add "$@" ;;
		forget)         cmd_forget "$@" ;;
		refresh)        cmd_refresh "$@" ;;
		--create-config) cmd_create_config "${1:-}" ;;
		--completion)   cmd_completion "${1:-}" ;;
		--stamp-version) cmd_stamp_version ;;
		--version)
			## name the FILE and its date, not just the number: my-tm is copied to
			## a root-owned path for the daemons rather than symlinked, and
			## /LINKS/bin/my-tm is a farm link whose own mtime is when the link
			## was created rather than when the target copy was promoted
			_vb=$(_self_file)
			version_string
			printf '  %s\n' "$_vb"
			printf '  %s\n' "$(stat -L -f '%Sm' -t '%Y-%m-%d %H:%M' "$_vb" 2>/dev/null)"
			;;
		--run-tests)    run_tests "$@" ;;
		*)
			## a dashed verb is answered by name, not refused as an option
			case "$CMD" in
				--*) is_command "${CMD#--}" &&
					err "no such option: $CMD -- you mean \`$US ${CMD#--}\`" ;;
			esac
			err "unknown command: $CMD  (see --help)" ;;
	esac
	EXIT_RC=$?
	return "$EXIT_RC"
}

#############################################################################
## TESTS
##   No network, no real backup disk, no root.  Everything destructive goes
##   through a stub PATH and is asserted on the recorded argv.
#############################################################################

T_PASS=0; T_FAIL=0; T_SKIP=0; T_ROOT=""
T_MYTM=""

t_ok()   { T_PASS=$(( T_PASS + 1 )); printf '   ok   %s\n' "$1"; }
t_bad()  { T_FAIL=$(( T_FAIL + 1 )); printf ' FAIL   %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
t_skip() { T_SKIP=$(( T_SKIP + 1 )); printf ' skip   %s  (%s)\n' "$1" "$2"; }

t_eq() {
	if [ "$2" = "$3" ]; then t_ok "$1"; else t_bad "$1" "expected '$3', got '$2'"; fi
}
t_ne() {
	if [ "$2" != "$3" ]; then t_ok "$1"; else t_bad "$1" "expected something other than '$3'"; fi
}
t_true()  { if "$@" >/dev/null 2>&1; then t_ok "$1"; else t_bad "$1" "command failed"; fi; }
## -e names the pattern: without it a pattern starting with a dash is read by
## grep as an option, and the check fails on a value that was right.
t_match() {
	if printf '%s' "$2" | grep -q -e "$3"; then t_ok "$1"; else t_bad "$1" "'$2' does not match /$3/"; fi
}

t_stub_dir() { printf '%s/stub\n' "$T_ROOT"; }

## Lines matching an extended REGEX. count_match is a FIXED string -- index() --
## and six assertions written as if it took a regex could never match, so the
## five that expected 0 passed whatever the code did.
t_count_re() { awk -v p="$1" '$0 ~ p { n++ } END { print n + 0 }'; }

## superscript footnote marks back to "(n)", so a test pattern stays readable
t_unsup() {
	perl -CSD -Mutf8 -pe 's/([⁰¹²³⁴⁵⁶⁷⁸⁹]+)/"(" . ($1 =~ tr{⁰¹²³⁴⁵⁶⁷⁸⁹}{0123456789}r) . ")"/ge'
}

## Append rows to the snapshot cache the way my-tm does, so its integrity
## header stays correct -- appending raw lines is exactly the damage the
## checksum exists to catch.
t_cache_add() {
	_cf=$(snapshots_cache_file)
	{ cache_read_checked "$_cf" 2>/dev/null; cat; } | cache_write_checked "$_cf"
}
t_calls()    { printf '%s/calls.log\n' "$T_ROOT"; }

## The stubs every test may rely on. hdiutil, lsof and plutil are NOT among
## them: a test that needs one writes it itself and REMOVES it again, because a
## stub left behind is the next test's hdiutil -- one that slept 60s cost the
## test after it exactly that.
t_make_stubs() {
	_s=$(t_stub_dir)
	mkdir -p "$_s"
	cat >"$_s/tmutil" <<_EOF
#!/bin/sh
printf 'tmutil %s\n' "\$*" >>"$(t_calls)"
case "\$1" in
  destinationinfo) printf '====================================================\nName          : TestStore\nKind          : Local\nMount Point   : $T_ROOT/store\nID            : 11111111-2222-3333-4444-555555555555\n====================================================\nName          : EjectedStore\nKind          : Local\nID            : 99999999-8888-7777-6666-555555555555\n' ;;
  listlocalsnapshots) printf 'Snapshots for disk %s:\ncom.apple.TimeMachine.2026-08-23-005931.local\ncom.apple.TimeMachine.2026-08-23-020001.local\n' "\$2" ;;
  verifychecksums) case "\$2" in *BADSUM*) printf '! %s\n' "\$2" ;; esac ;;
  status) printf 'Backup session status:\n{\n    Running = 0;\n}\n' ;;
  isexcluded) if grep -qxF "\$2" "$T_ROOT/tm.excluded" 2>/dev/null; then printf '[Excluded]  %s\n' "\$2"; else printf '[Included]    %s\n' "\$2"; fi ;;
  addexclusion) printf '%s\n' "\$3" >>"$T_ROOT/tm.excluded" ;;
  removeexclusion) grep -vxF "\$3" "$T_ROOT/tm.excluded" >"$T_ROOT/tm.excluded.new" 2>/dev/null; mv -f "$T_ROOT/tm.excluded.new" "$T_ROOT/tm.excluded" 2>/dev/null ;;
  *) : ;;
esac
exit 0
_EOF
	## no host is reachable in the suite: a real ssh would wait out the
	## timeout, or worse, actually connect to something
	## Nothing the suite does may reach a person: every notification goes to
	## this log (see notify), and osascript -- the fallback notifier -- is a
	## stub that only records, in case anything ever bypasses the switch.
	MY_TM_NOTIFY_LOG="$T_ROOT/notify.log"; export MY_TM_NOTIFY_LOG
	cat >"$_s/osascript" <<_EOF
#!/bin/sh
printf 'osascript %s\n' "\$*" >>"$(t_calls)"
exit 0
_EOF
	chmod 0755 "$_s/osascript"
	cat >"$_s/ssh" <<_EOF
#!/bin/sh
printf 'ssh %s\n' "\$*" >>"$(t_calls)"
exit 255
_EOF
	cat >"$_s/scp" <<_EOF
#!/bin/sh
printf 'scp %s\n' "\$*" >>"$(t_calls)"
exit 255
_EOF
	cat >"$_s/diskutil" <<_EOF
#!/bin/sh
printf 'diskutil %s\n' "\$*" >>"$(t_calls)"
case "\$1" in
  mount|unmount) exit 0 ;;
esac
if [ "\$1" = "info" ] && [ "\$2" != "-plist" ]; then
  case "\$2" in
    UnmountedStore) printf '   Volume Name: UnmountedStore\n   Mounted: No\n' ;;
    MountedStore)   printf '   Volume Name: MountedStore\n   Mounted: Yes\n' ;;
    *)              printf 'Could not find disk: %s\n' "\$2" ;;
  esac
  exit 0
fi
case "\$1 \$2" in
  "info -plist")
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict><key>DeviceIdentifier</key><string>disk9s1</string><key>VolumeUUID</key><string>AAAABBBB-CCCC-DDDD-EEEE-FFFF00001111</string></dict></plist>\n' ;;
  "apfs listSnapshots")
    printf 'Snapshots for disk9s1\n|\n+-- F3888E2B-595F-4B7D-A126-FF7E7449EDB8\n|   Name:        com.apple.TimeMachine.2026-08-20-155805.backup\n|   XID:         924\n+-- A2888E2B-595F-4B7D-A126-FF7E7449EDB9\n|   Name:        com.apple.TimeMachine.2026-08-22-145625.backup\n|   XID:         925\n' ;;
esac
exit 0
_EOF
	cat >"$_s/mount_apfs" <<_EOF
#!/bin/sh
printf 'mount_apfs %s\n' "\$*" >>"$(t_calls)"
exit 0
_EOF
	cat >"$_s/launchctl" <<_EOF
#!/bin/sh
printf 'launchctl %s\n' "\$*" >>"$(t_calls)"
exit 0
_EOF
	cat >"$_s/locate.mklocatedb" <<_EOF
#!/bin/sh
printf 'mklocatedb\n' >>"$(t_calls)"
cat >/dev/null
printf 'FAKEDB\n'
exit 0
_EOF
	chmod 0755 "$_s"/*
	return 0
}

## the real macOS 26 manifest shape, so a future OS change fails a test rather
## than quietly producing a wrong number
t_make_manifest() {
	cat >"$T_ROOT/store/backup_manifest.plist" <<'_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
	<date>2026-08-20T13:58:05Z</date>
	<dict>
		<key>maximumFileID</key>
		<integer>12067179</integer>
		<key>startDate</key>
		<date>2026-08-20T13:56:46Z</date>
		<key>stats</key>
		<dict>
			<key>changed</key>
			<dict>
				<key>count</key>
				<integer>51312</integer>
				<key>logicalSize</key>
				<integer>41459394501</integer>
				<key>physicalSize</key>
				<integer>41633693696</integer>
			</dict>
			<key>propagated</key>
			<dict>
				<key>count</key>
				<integer>4205393</integer>
				<key>logicalSize</key>
				<integer>1617166291587</integer>
				<key>physicalSize</key>
				<integer>1543881437184</integer>
			</dict>
		</dict>
		<key>volumeStoreInfo</key>
		<dict>
			<key>48F8675E-3FC9-4D16-8044-E3F0B3D4E0C6</key>
			<dict>
				<key>groupUUID</key>
				<string>48F8675E-3FC9-4D16-8044-E3F0B3D4E0C6</string>
				<key>name</key>
				<string>Data</string>
				<key>role</key>
				<integer>64</integer>
			</dict>
		</dict>
		<key>xid</key>
		<integer>250008</integer>
	</dict>
</array>
</plist>
_EOF
	return 0
}

t_setup() {
	RUN_CACHE=0
	T_ROOT=$(tmp_dir test) || err "cannot create a test dir"
	T_MYTM=$(abs_path "$0")
	mkdir -p "$T_ROOT/store" "$T_ROOT/cache" "$T_ROOT/ucache" "$T_ROOT/mount" "$T_ROOT/home"
	mkdir -p "$T_ROOT/store/2026-08-23-101010.inprogress" "$T_ROOT/store/2026-08-19-090000.interrupted"
	: >"$(t_calls)"
	t_make_stubs
	t_make_manifest
	CACHE_DIR="$T_ROOT/cache"
	CACHE_DIR_USER="$T_ROOT/ucache"
	MOUNT_ROOT="$T_ROOT/mount"
	LOG_DIR="$T_ROOT/log"
	FIRMLINK="$T_ROOT/mount"
	CACHE_TTL=3600
	## hermetic: loc_param re-reads the loaded config files
	CONFIG_SOURCED=""
	## hermetic: a site file of the suite's own, absent until a test writes it,
	## so no search reaches the real site's config directory
	SITE_CONF="$T_ROOT/site.conf"; read_site
	HOME="$T_ROOT/home"
	PATH="$(t_stub_dir):$PATH"
	export PATH HOME
	printf 'store\t%s\t\n' "$T_ROOT/store" >"$T_ROOT/cache/locations.tsv"
	printf 'remote\thost1:/Volumes/TM.Ext\t/usr/local/sbin\n' >>"$T_ROOT/cache/locations.tsv"
	return 0
}

t_teardown() {
	[ -n "$T_ROOT" ] && [ -d "$T_ROOT" ] && rm -rf "$T_ROOT"
	return 0
}

#### the tests ##############################################################

t_test_ids() {
	printf '\nIDs\n'
	_a=$(snap_id "UUID-1" "2026-08-20-155805")
	_b=$(snap_id "UUID-1" "2026-08-20-155805")
	t_eq "ID is deterministic across calls" "$_a" "$_b"
	t_eq "ID is ID_LEN chars" "${#_a}" "$ID_LEN"
	_c=$(snap_id "UUID-2" "2026-08-20-155805")
	t_ne "a different destination gives a different ID" "$_c" "$_a"
	_d=$(snap_id "UUID-1" "2026-08-20-155806")
	t_ne "a different timestamp gives a different ID" "$_d" "$_a"
	_l7=$(snap_id "UUID-1" "2026-08-20-155805" 7)
	t_eq "escalation to 7 keeps the 6-char prefix" "$(printf '%s' "$_l7" | cut -c1-6)" "$_a"
	_full=$(crock32 "$(md5_hex "x")")
	t_eq "crock32 yields 8 characters" "${#_full}" "8"
	if printf '%s' "$_full" | grep -q '[ilou]'; then
		t_bad "crock32 excludes i l o u" "got '$_full'"
	else
		t_ok "crock32 excludes i l o u"
	fi
	## a cache wipe must not change anything
	rm -f "$(snapshots_cache_file)"
	t_eq "ID survives a cache wipe" "$(snap_id "UUID-1" "2026-08-20-155805")" "$_a"
}

t_test_handles() {
	printf '\nHandles vs IDs\n'
	if is_id_word "backup"; then
		t_bad "'backup' does not read as an ID" "it contains a 'u', which Crockford excludes"
	else
		t_ok "'backup' does not read as an ID (it has a u)"
	fi
	t_true is_id_word "k7f2q9"
	if is_id_word "k7f2q9x"; then t_ok "'k7f2q9x' reads as an ID (refused as a handle)"
	else t_bad "'k7f2q9x' should read as an ID" ""; fi
	if is_id_word "my-store"; then t_bad "'my-store' should not read as an ID" ""
	else t_ok "'my-store' is a fine handle"; fi
	if is_id_word "abcde"; then t_bad "5 chars should not read as an ID" ""
	else t_ok "5 chars is too short to be an ID"; fi
}

t_test_ttl() {
	printf '\nTTL parsing\n'
	t_eq "7m"    "$(parse_ttl 7m)"    "420"
	t_eq "4h"    "$(parse_ttl 4h)"    "14400"
	t_eq "5h3m"  "$(parse_ttl 5h3m)"  "18180"
	t_eq "2d"    "$(parse_ttl 2d)"    "172800"
	if parse_ttl "4" >/dev/null 2>&1; then t_bad "a bare '4' must be refused" ""
	else t_ok "a bare '4' is refused (the unit is the point)"; fi
	if parse_ttl "0m" >/dev/null 2>&1; then t_bad "'0m' must be refused" ""
	else t_ok "'0m' is refused"; fi
	if parse_ttl "4x" >/dev/null 2>&1; then t_bad "'4x' must be refused" ""
	else t_ok "'4x' is refused"; fi
}

t_test_format() {
	printf '\nFormatting\n'
	t_eq "bytes: 1024"        "$(human_bytes 1024)"        "1.00K"
	t_eq "bytes: 1590000000000" "$(human_bytes 1590000000000)" "1.45T"
	t_eq "bytes: -"           "$(human_bytes -)"           "-"
	t_eq "count: 17900"       "$(human_count 17900)"       "17.9k"
	t_eq "count: 4500000"     "$(human_count 4500000)"     "4.5M"
	t_eq "age: 840s"          "$(human_age 840)"           "14m"
	t_eq "age: 2 days"        "$(human_age 180000)"        "2d"
	t_eq "timestamp display"  "$(ts_display 2026-08-20-155805)" "2026-08-20_1558.05"
	t_eq "epoch roundtrip"    "$(ts_to_epoch 2026-08-20-155805)" \
	                          "$(date -j -f '%Y-%m-%d-%H%M%S' 2026-08-20-155805 '+%s')"
}

t_test_manifest() {
	printf '\nManifest parser (real macOS shape)\n'
	_out=$(manifest_parse "$T_ROOT/store")
	_rows=$(printf '%s\n' "$_out" | count_lines)
	t_eq "one row per snapshot record" "$_rows" "1"
	_want=$(date -j -u -f '%Y-%m-%d %H:%M:%S' '2026-08-20 13:58:05' '+%s')
	t_eq "date -> epoch (awk civil days == date(1))" "$(printf '%s' "$_out" | cut -f1)" "$_want"
	t_eq "changed.count"          "$(printf '%s' "$_out" | cut -f2)" "51312"
	t_eq "changed.physicalSize"   "$(printf '%s' "$_out" | cut -f3)" "41633693696"
	t_eq "propagated.logicalSize" "$(printf '%s' "$_out" | cut -f4)" "1617166291587"
	t_eq "volume name"            "$(printf '%s' "$_out" | cut -f5)" "Data"
	t_eq "xid"                    "$(printf '%s' "$_out" | cut -f6)" "250008"
}

t_test_states() {
	printf '\nSnapshot states\n'
	_st=$(snap_states store)
	t_match "the .inprogress leftover is seen" "$_st" "2026-08-23-101010.*inprogress"
	t_match "the .interrupted leftover is seen" "$_st" "2026-08-19-090000.*interrupted"
}

t_test_thin() {
	printf '\nThin policy (selection only, nothing is deleted)\n'
	_now=$(date -j -f '%Y-%m-%d-%H%M%S' '2026-08-24-120000' '+%s')
	_rows=$(mktemp "$T_ROOT/thin.XXXXXX")
	## four backups inside one hour, then one a day for 10 days, then monthly
	for _h in 00 15 30 45; do
		_ts="2026-08-24-11${_h}00"
		printf '%s\t%s\n' "$_ts" "$(ts_to_epoch "$_ts")" >>"$_rows"
	done
	for _d in 14 15 16 17 18 19 20 21 22 23; do
		_ts="2026-08-${_d}-030000"
		printf '%s\t%s\n' "$_ts" "$(ts_to_epoch "$_ts")" >>"$_rows"
	done
	for _m in 02 03 04 05; do
		_ts="2026-${_m}-10-030000"
		printf '%s\t%s\n' "$_ts" "$(ts_to_epoch "$_ts")" >>"$_rows"
	done

	_dec=$(thin_select "24h:hourly 7d:daily" "$_now" <"$_rows")
	_keep=$(printf '%s\n' "$_dec" | awk -F'\t' '$1 == "keep"' | count_lines)
	_del=$(printf '%s\n' "$_dec" | awk -F'\t' '$1 == "del"' | count_lines)
	t_eq "hourly bucket keeps one of four same-hour backups" \
		"$(printf '%s\n' "$_dec" | awk -F'\t' '$1 == "keep" && $2 ~ /2026-08-24-11/' | count_lines)" "1"
	t_eq "the newest of the hour is the keeper" \
		"$(printf '%s\n' "$_dec" | awk -F'\t' '$1 == "keep" && $2 ~ /2026-08-24-11/ {print $2}')" \
		"2026-08-24-114500"
	t_eq "everything older than the last span is kept (no * rule)" \
		"$(printf '%s\n' "$_dec" | awk -F'\t' '$1 == "keep" && $2 ~ /2026-0[2345]/' | count_lines)" "4"
	t_eq "total decisions == rows in" "$(( _keep + _del ))" "$(count_lines < "$_rows")"

	_dec2=$(thin_select "24h:hourly 7d:daily *:none" "$_now" <"$_rows")
	t_eq "*:none deletes everything past the last span" \
		"$(printf '%s\n' "$_dec2" | awk -F'\t' '$1 == "keep" && $2 ~ /2026-0[2345]/' | count_lines)" "0"

	_dec3=$(thin_select "24h:hourly 7d:daily *:yearly" "$_now" <"$_rows")
	t_eq "*:yearly keeps one per year" \
		"$(printf '%s\n' "$_dec3" | awk -F'\t' '$1 == "keep" && $2 ~ /2026-0[2345]/' | count_lines)" "1"

	_dec4=$(thin_select "*:all" "$_now" <"$_rows")
	t_eq "*:all keeps everything" \
		"$(printf '%s\n' "$_dec4" | awk -F'\t' '$1 == "del"' | count_lines)" "0"
	rm -f "$_rows"
}

## Per-location parameters. Adversarial: the host's set_location_parameters
## must run AFTER the site's and win, the site's must still apply where the host
## says nothing, nothing set for one location may leak into my-tm, a location
## nobody names gets the _DEFAULT, HEALTH_MAX_AGE=0 must not fail and a bare
## number must not be read as seconds, and a config still setting an old name
## must stop my-tm instead of being ignored.
t_test_location_parameters() {
	printf '\nPer-location parameters\n'
	_lp_save="$CONFIG_SOURCED"; _lp_thin="$THIN_POLICY_TO_KEEP_DEFAULT"
	## a site config loaded before the tests may still carry the old name
	unset THIN_POLICY_TO_KEEP
	unset -f set_location_parameters 2>/dev/null
	THIN_POLICY_TO_KEEP_DEFAULT="24h:hourly"
	# shellcheck disable=SC2016  # writing config files: $LOCATION is their own
	{
		printf 'set_location_parameters() {\n'
		printf '\tcase "$LOCATION" in\n'
		printf '\t\tstore) THIN_POLICY_TO_KEEP="site-store"; HEALTH_MAX_AGE="0" ;;\n'
		printf '\t\tother) THIN_POLICY_TO_KEEP="site-other" ;;\n'
		printf '\tesac\n}\n'
	} >"$T_ROOT/site.conf"
	# shellcheck disable=SC2016  # same
	{
		printf 'set_location_parameters() {\n'
		printf '\tcase "$LOCATION" in\n'
		printf '\t\tstore) THIN_POLICY_TO_KEEP="host-store" ;;\n'
		printf '\tesac\n}\n'
	} >"$T_ROOT/host.conf"
	CONFIG_SOURCED=" $T_ROOT/site.conf $T_ROOT/host.conf"
	t_eq "the host's value wins over the site's" "$(loc_param store THIN_POLICY_TO_KEEP)" "host-store"
	t_eq "the site's still applies where the host says nothing" "$(loc_param store HEALTH_MAX_AGE)" "0"
	t_eq "and for a location only the site names" "$(loc_param other THIN_POLICY_TO_KEEP)" "site-other"
	t_eq "a location nobody names gets THIN_POLICY_TO_KEEP_DEFAULT" "$(loc_param nosuch THIN_POLICY_TO_KEEP)" "24h:hourly"
	loc_param store THIN_POLICY_TO_KEEP >/dev/null
	_lp_fn=undefined; command -v set_location_parameters >/dev/null 2>&1 && _lp_fn=defined
	t_eq "nothing leaks into my-tm itself" "${THIN_POLICY_TO_KEEP-unset} $_lp_fn" "unset undefined"

	## HEALTH_MAX_AGE per location, as health reads it
	# shellcheck disable=SC2016  # writing a config file
	printf 'set_location_parameters() { case "$LOCATION" in store) HEALTH_MAX_AGE="0" ;; esac; }\n' >"$T_ROOT/age.conf"
	CONFIG_SOURCED=" $T_ROOT/age.conf"
	_lp_h=$(cmd_health store 2>&1)
	t_match "HEALTH_MAX_AGE=0 shows the age as information" "$_lp_h" "no age expected"
	t_eq "and does not fail it" "$(printf '%s\n' "$_lp_h" | count_match 'store: newest backup is')" "0"
	# shellcheck disable=SC2016  # writing a config file
	printf 'set_location_parameters() { case "$LOCATION" in store) HEALTH_MAX_AGE="48" ;; esac; }\n' >"$T_ROOT/age.conf"
	_lp_h=$(cmd_health store 2>&1)
	t_match "a HEALTH_MAX_AGE without a unit is refused, not read as seconds" "$_lp_h" "give it a unit"
	CONFIG_SOURCED=""
	_lp_h=$(cmd_health store 2>&1)
	t_match "HEALTH_MAX_AGE_DEFAULT still fails an old backup" "$_lp_h" "store: newest backup is"
	CONFIG_SOURCED="$_lp_save"; THIN_POLICY_TO_KEEP_DEFAULT="$_lp_thin"

	## an old name stops my-tm, and names what replaced it
	printf 'POST_BACKUP_PER_LOCATION="store none"\n' >"$T_ROOT/old.conf"
	_lp_out=$(MY_TM_CONFIG="$T_ROOT/old.conf" dash "$T_MYTM" status 2>&1)
	t_match "a config setting an old name is refused" "$_lp_out" "POST_BACKUP_PER_LOCATION is no longer read"
	t_match "and the replacement is named" "$_lp_out" "use set_location_parameters instead"
	rm -f "$T_ROOT/site.conf" "$T_ROOT/host.conf" "$T_ROOT/age.conf" "$T_ROOT/old.conf"
	return 0
}

t_test_config() {
	printf '\nConfig\n'
	_f="$T_ROOT/gen.conf"
	cmd_create_config "$_f" >/dev/null
	t_true test -f "$_f"
	_stdout=$(cmd_create_config)
	t_eq "stdout form and file form are identical" "$(cat "$_f")" "$_stdout"
	## err() exits, so every "must be refused" case runs in a subshell
	if ( cmd_create_config "$_f" ) >/dev/null 2>&1; then
		t_bad "--create-config must refuse to overwrite" ""
	else
		t_ok "--create-config refuses to overwrite"
	fi
	t_true sh -n "$_f"
	t_match "the default config carries no site-specific values" \
		"$(count_match 'TM_GROUP=""' < "$_f")" "1"
	## a tunable the body reads but the template never names is unreachable:
	## nobody can set it, and nobody knows it is there
	for _c_k in ATTACH_QUIET ATTACH_POLL; do
		t_eq "$_c_k is in the default config" "$(count_match "$_c_k=" < "$_f")" "1"
	done
	t_eq "the default config spells DEFAULT_CMD as a verb" \
		"$(count_match 'DEFAULT_CMD="status"' < "$_f")" "1"

	## The old DEFAULT_CMD spelling is no longer translated (2026-11-04: every
	## machine's config spells it as a verb). It must still be ANSWERED rather
	## than silently wrong, and it is -- by the dispatcher's dashed-verb hint,
	## which names the verb meant. Run as a real process: the hint ends in err,
	## which exits, so calling it in-process would end the suite.
	_c_conf="$T_ROOT/defcmd.conf"
	printf 'DEFAULT_CMD="--status"\n' >"$_c_conf"
	_c_out=$(MY_TM_CONFIG="$_c_conf" "$T_MYTM" 2>&1; echo "rc=$?")
	t_match "a DEFAULT_CMD still spelled --status is answered, not obeyed quietly" \
		"$_c_out" "no such option: --status"
	t_match "and the answer names the verb meant" "$_c_out" "status"
	t_eq "and it fails rather than running something else" \
		"$(printf '%s\n' "$_c_out" | awk -F= '/^rc=/ { print ($2 == 0 ? "0" : "non-zero") }')" "non-zero"
	rm -f "$_c_conf"
}

## One shared location list. Adversarial: a per-user copy used to be written
## whenever the shared dir was not writable, and read back only for that user --
## so a location added that way looked registered while no daemon (all root)
## ever saw it. It must not be written, must not be read, and must not vanish
## silently either.
t_test_one_shared_location_list() {
	printf '\nOne shared location list\n'
	_sl_cd="$CACHE_DIR"; _sl_cu="$CACHE_DIR_USER"

	t_eq "the list is the shared one, whoever runs my-tm" \
		"$(locations_file)" "$CACHE_DIR/locations.tsv"

	## a per-user list is not read ...
	mkdir -p "$CACHE_DIR_USER"
	printf 'mine\t%s/store\t\n' "$T_ROOT" >"$CACHE_DIR_USER/locations.tsv"
	t_eq "a per-user list is not read" \
		"$(locations_registered | count_match 'mine')" "0"
	## ... and not passed off as a location
	t_eq "so it is no location either" "$(locations_all | count_match 'mine')" "0"
	## ... but it is named, with what to do about it
	_sl_out=$(cmd_status 2>&1)
	t_match "status names the file that is no longer read" "$_sl_out" "no longer read"
	t_match "and how to add it again as root" "$_sl_out" "add $T_ROOT/store mine"
	rm -f "$CACHE_DIR_USER/locations.tsv"
	t_eq "with no such file, status says nothing about it" \
		"$(cmd_status 2>&1 | count_match 'no longer read')" "0"

	## writing it where it is not ours to write: refuse, and name the command
	_sl_ro="$T_ROOT/ro-cache"
	mkdir -p "$_sl_ro"; : >"$_sl_ro/locations.tsv"; chmod 0444 "$_sl_ro/locations.tsv"
	CACHE_DIR="$_sl_ro"
	_sl_err=$( ( cmd_add "$T_ROOT/store" newloc ) 2>&1 >/dev/null )
	t_match "add refuses a list it cannot write" "$_sl_err" "needs root"
	t_match "and names the command to run again" "$_sl_err" "add $T_ROOT/store newloc"
	t_eq "and wrote nothing" "$(count_match 'newloc' < "$_sl_ro/locations.tsv")" "0"
	chmod 0644 "$_sl_ro/locations.tsv"; rm -rf "$_sl_ro"
	CACHE_DIR="$_sl_cd"; CACHE_DIR_USER="$_sl_cu"
	return 0
}

## A handle is a file name and a TAB-separated field, not free text.
## Adversarial: add took ANY handle, so "a/b" would have written outside
## $FIRMLINK, a tab would have split the row into different columns, and "-f"
## would have read as an option wherever the handle is passed on.
t_test_handle_characters() {
	printf '\nHandles are file names, and checked as such\n'
	_hc_f=$(locations_file)
	_hc_before=$(cat "$_hc_f" 2>/dev/null)
	for _hc_bad in "a/b" "with space" "-dash" ".dot" "tab$(printf '\t')ped" 'semi;colon' 'star*'; do
		_hc_out=$( ( cmd_add "$T_ROOT/store" "$_hc_bad" ) 2>&1 >/dev/null )
		t_match "refused: '$_hc_bad'" "$_hc_out" "cannot be a handle"
	done
	t_eq "and none of them was written" "$(cat "$_hc_f" 2>/dev/null)" "$_hc_before"

	## A handle that IS a command could never be reached: the parser takes the
	## verb before anything has read the location list. Adversarial: a word
	## that merely starts like one must still be accepted.
	t_match "refused: 'backup', because it is a command" \
		"$( ( cmd_add "$T_ROOT/store" backup ) 2>&1 >/dev/null )" "is a command"
	t_eq "(and it was not written either)" "$(cat "$_hc_f" 2>/dev/null)" "$_hc_before"
	cmd_add "$T_ROOT/store" backups >/dev/null 2>&1
	t_eq "'backups' only starts like one, so it is a handle" \
		"$(locations_registered | awk -F'\t' '$1 == "backups"' | count_lines)" "1"
	printf '%s\n' "$_hc_before" | cache_write_locations

	## the one the design needs
	cmd_add "$T_ROOT/store" "horse@ada" >/dev/null 2>&1
	t_eq "horse@ada is a handle" \
		"$(locations_registered | awk -F'\t' '$1 == "horse@ada"' | count_lines)" "1"
	## ... and it works as a location, file names and all
	t_eq "and resolves to its target" "$(loc_target 'horse@ada')" "$T_ROOT/store"
	printf '%s\n' "$_hc_before" | cache_write_locations
	return 0
}

t_test_locations() {
	printf '\nLocations (add / forget)\n'
	_f="$T_ROOT/cache/locations.tsv"
	_before=$(cat "$_f")
	mkdir -p "$T_ROOT/store2"
	( cmd_add "$T_ROOT/store2" "extra" ) >/dev/null 2>&1
	t_match "the new line appears" "$(cat "$_f")" "^extra	"
	t_eq "the rest of the file is byte-identical" \
		"$(grep -v '^extra	' "$_f")" "$_before"
	if ( cmd_add "$T_ROOT/store2" "extra" ) >/dev/null 2>&1; then
		t_bad "a duplicate handle must be refused" ""
	else
		t_ok "a duplicate handle is refused"
	fi
	if ( cmd_add "$T_ROOT/store2" "k7f2q9" ) >/dev/null 2>&1; then
		t_bad "a handle in the ID alphabet must be refused" ""
	else
		t_ok "a handle in the ID alphabet is refused"
	fi
	if ( cmd_add "$T_ROOT/does-not-exist" "nope" ) >/dev/null 2>&1; then
		t_bad "a bad folder must be refused" ""
	else
		t_ok "a bad folder is refused before any write"
	fi
	t_eq "nothing was written for the refused adds" \
		"$(awk -F'\t' '$1 == "nope" || $1 == "k7f2q9"' "$_f" | count_lines)" "0"
	( cmd_forget "extra" ) >/dev/null 2>&1
	t_eq "forget removes exactly its line" "$(cat "$_f")" "$_before"
	if ( cmd_forget "nosuch" ) >/dev/null 2>&1; then
		t_bad "forget must refuse an unknown handle" ""
	else
		t_ok "forget refuses an unknown handle"
	fi
}

t_test_ladder() {
	printf '\nDispatch ladder\n'
	t_eq "a handle is rung 2"        "$(classify_one store  | cut -f1)" "loc"
	t_eq "a glob is rung 4"          "$(classify_one 'inv*.pdf' | cut -f1)" "glob"
	t_eq "a glob with a slash stays a glob" \
	                                 "$(classify_one '/tmp/inv*.pdf' | cut -f1)" "glob"
	t_eq "a slashed word is a path"  "$(classify_one '/etc/hosts' | cut -f1)" "path"
	t_eq "a bare unknown name is a search" \
	                                 "$(classify_one 'report-xyz.odt' | cut -f1)" "glob"
	_probe="$T_ROOT/inpwd.txt"; : >"$_probe"
	_old="$PWD"; cd "$T_ROOT" || return 1
	t_eq "a name that exists in \$PWD is a path" "$(classify_one inpwd.txt | cut -f1)" "path"
	cd "$_old" || return 1
	t_eq "a path inside a known store is rung 3" \
		"$(classify_one "$T_ROOT/store/2026-08-23-101010.inprogress" | cut -f1)" "loc"
	rm -f "$_probe"
}

t_test_mount_records() {
	printf '\nMount bookkeeping\n'
	_mp="$T_ROOT/mount/.mnt/store/2026-08-20-155805"
	mkdir -p "$_mp"
	mount_record_add "abc123" "store" "$_mp" 900 "transient"
	t_eq "the record is written" "$(mounts_read_all | awk -F'\t' -v m="$_mp" '$3 == m' | count_lines)" "1"
	_ttl=$(mounts_read_all | awk -F'\t' -v m="$_mp" '$3 == m {print $5}')
	t_eq "the TTL is stored"  "$_ttl" "900"
	_flags=$(mounts_read_all | awk -F'\t' -v m="$_mp" '$3 == m {print $7}')
	t_eq "the flag is stored" "$_flags" "transient"
	mount_record_add "abc123" "store" "$_mp" 1800 ""
	t_eq "re-recording replaces rather than duplicates" \
		"$(mounts_read_all | awk -F'\t' -v m="$_mp" '$3 == m' | count_lines)" "1"
	## nothing is really mounted, so the sweep must drop the record, not act on it
	sweep >/dev/null 2>&1
	t_eq "the sweep drops a record with no real mount behind it" \
		"$(mounts_read_all | awk -F'\t' -v m="$_mp" '$3 == m' | count_lines)" "0"
	t_eq "and it never called umount" \
		"$(count_match 'umount ' < "$(t_calls)")" "0"
	mount_record_drop "$_mp"
}

t_test_version_store() {
	printf '\nVersion store\n'
	printf '2026-08-20-155805\t/Users/x/a.txt\t111\t222\t333\n' | vs_put store
	_hit=$(vs_lookup store 2026-08-20-155805 /Users/x/a.txt)
	t_eq "a stored fact comes back" "$_hit" "$(printf '111\t222\t333')"
	if vs_lookup store 2026-08-20-155805 /Users/x/missing.txt >/dev/null 2>&1; then
		t_bad "an unknown path must miss" ""
	else
		t_ok "an unknown path misses"
	fi
	printf '2026-08-21-155805\t/Users/x/a.txt\t-\t-\t-\n' | vs_put store
	t_eq "a verified absence is a fact too" \
		"$(vs_lookup store 2026-08-21-155805 /Users/x/a.txt)" "$(printf -- '-\t-\t-')"
	t_eq "two snapshots are covered for this path" "$(vs_covered_count store)" "2"
}

t_test_atomic() {
	printf '\nAtomic writes\n'
	_f="$T_ROOT/atomic.txt"
	printf 'first\n' | atomic_write "$_f"
	t_eq "content lands" "$(cat "$_f")" "first"
	printf 'second\n' | atomic_write "$_f"
	t_eq "content is replaced" "$(cat "$_f")" "second"
	t_eq "no temp files are left behind" \
		"$(find "$T_ROOT" -name '.my-tm.*' | count_lines)" "0"

	## REGRESSION: mktemp makes 0600 and mv carried that onto every target, so
	## the shared cache was unreadable to the group it is shared with. The
	## directory decides now.
	_ad="$T_ROOT/grp"; mkdir -p "$_ad"; chmod 0750 "$_ad"
	printf 'x\n' | atomic_write "$_ad/f"
	t_eq "in a group-readable directory the group may read it" \
		"$(stat -f '%Sp' "$_ad/f")" "-rw-r-----"
	chmod 0600 "$_ad/f"
	printf 'y\n' | atomic_write "$_ad/f"
	t_eq "a rewrite restores that, instead of keeping 0600" \
		"$(stat -f '%Sp' "$_ad/f")" "-rw-r-----"
	_pd="$T_ROOT/priv"; mkdir -p "$_pd"; chmod 0700 "$_pd"
	printf 'z\n' | atomic_write "$_pd/f"
	t_eq "in a private directory it stays private" \
		"$(stat -f '%Sp' "$_pd/f")" "-rw-------"
	rm -rf "$_ad" "$_pd"
	## and what my-tm writes by plain redirection is never world-readable.
	## Adversarial: start the script under launchd's permissive umask 022 --
	## an in-process check inherits whatever the caller's umask happens to be,
	## and passed without the fix whenever that was already restrictive.
	# shellcheck disable=SC2016  # $0 and $1 belong to the child shell
	(umask 022; /bin/dash -c '"$0" --create-config "$1" >/dev/null 2>&1' "$T_MYTM" "$T_ROOT/umask.conf")
	t_eq "a file written by plain redirect is not world-readable, even under umask 022" \
		"$(stat -f '%Sp' "$T_ROOT/umask.conf" 2>/dev/null | cut -c8-10)" "---"
	rm -f "$T_ROOT/umask.conf"
}

t_test_plists() {
	printf '\nJob plists\n'
	_out=$(plist_schedule "on-boot")
	t_match "on-boot -> RunAtLoad" "$_out" "RunAtLoad"
	_out=$(plist_schedule "1800s")
	t_match "1800s -> StartInterval" "$_out" "<integer>1800</integer>"
	_out=$(plist_schedule "03:30")
	t_match "HH:MM -> StartCalendarInterval" "$_out" "StartCalendarInterval"
	t_match "the hour is parsed"   "$_out" "<key>Hour</key><integer>3</integer>"
	t_match "the minute is parsed" "$_out" "<key>Minute</key><integer>30</integer>"
	_out=$(plist_schedule "Mon 03:30")
	t_match "a weekday is parsed" "$_out" "<key>Weekday</key><integer>1</integer>"
	_out=$(plist_schedule "on-boot 03:30 15:30")
	t_match "combined: RunAtLoad survives" "$_out" "RunAtLoad"
	t_eq "combined: two calendar entries" \
		"$(printf '%s' "$_out" | count_match '<key>Hour</key>')" "2"

	## the whole plist must lint
	_pl="$T_ROOT/test.plist"
	{
		printf '<?xml version="1.0" encoding="UTF-8"?>\n'
		printf '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
		printf '<plist version="1.0">\n<dict>\n'
		printf '\t<key>Label</key>\n\t<string>test</string>\n'
		plist_schedule "on-boot Mon 03:30"
		printf '</dict>\n</plist>\n'
	} >"$_pl"
	if plutil -lint "$_pl" >/dev/null 2>&1; then
		t_ok "the generated plist lints"
	else
		t_bad "the generated plist does not lint" "$(plutil -lint "$_pl" 2>&1)"
	fi
}

t_test_rm_dryrun() {
	printf '\nrm (dry run only: no test ever deletes a snapshot)\n'
	snapshots_cache_invalidate
	_rows=$(snapshots_get store)
	_id=$(printf '%s\n' "$_rows" | head -n 1 | awk -F'\t' '{print $4}')
	_ts=$(printf '%s\n' "$_rows" | head -n 1 | awk -F'\t' '{print $2}')
	if [ -z "$_id" ]; then
		t_skip "rm dry run" "no snapshots enumerated from the stub"
		return 0
	fi
	: >"$(t_calls)"
	_out=$( ( cmd_rm "$_id" ) 2>&1 )
	t_match "the dry run names the snapshot" "$_out" "$_id"
	t_match "it says it is a dry run" "$_out" "dry run"
	t_match "the dry run shows the exact command line that would run" \
		"$_out" "would run: tmutil delete -d $T_ROOT/store -t $_ts\$"
	t_eq "nothing was deleted without the word go" \
		"$(count_match 'tmutil delete' < "$(t_calls)")" "0"

	## with `go`, a backup-store snapshot needs root: unprivileged must refuse,
	## and must still not have run anything.
	: >"$(t_calls)"
	_out=$( ( cmd_rm "$_id" go ) 2>&1 )
	t_match "with go but without root it refuses" "$_out" "needs root"
	t_eq "and still nothing was deleted" \
		"$(count_match 'tmutil delete' < "$(t_calls)")" "0"
}

## COMMANDS, one per line and sorted -- what the two coverage checks below
## compare --help and the completion against.
t_commands_sorted() {
	printf '%s' "$COMMANDS" | tr -s ' \n' '\n' | grep -v '^$' | LC_ALL=C sort -u
}

t_test_help() {
	printf '\n--help and command coverage\n'
	_u=$(usage)
	## the usage line names the tool as it was INVOKED (my-tm, my-tm.sh, ...)
	t_match "usage starts with the standard line" "$_u" "^usage: $US \[OPTIONS\]"
	t_match "mount --help explains the TTL" "$(usage_mount)" "CANNOT BE DELETED"
	## every admin flag named in the usage block must be dispatchable
	_missing=""
	for _c in $(printf '%s\n' "$_u" | sed -nE 's/^ *(--[a-z-]+).*/\1/p' | sort -u); do
		case "$_c" in
			--all|--limit|--json|--force|--verbose|--debug|--deepdebug|--source) continue ;;
		esac
		## a command is "dispatchable" when some case arm names it -- either in
		## the command switch or, like --config, in the option parser
		grep -qE "^[[:space:]]*(--[a-z-]+\|)*${_c}[)|=]" "$0" 2>/dev/null ||
			_missing="$_missing $_c"
	done
	if [ -z "$_missing" ]; then
		t_ok "every flag in the usage block is dispatchable"
	else
		t_bad "flags in --help with no dispatch arm" "$_missing"
	fi
	## ...and the VERBS, both ways: a command added to COMMANDS and never
	## written up is one nobody can find, and a command written up and since
	## removed is a promise the tool no longer keeps. `trigger` and `stop`
	## were in the dispatch and in neither place.
	## The usage text is an UNQUOTED heredoc, so a bare backtick is command
	## substitution: one of them ran `backup` as a command and another
	## swallowed the word it was quoting. Every backtick in there is escaped.
	_h_body=$(sed -n '/^usage() {$/,/^}$/p' "$T_MYTM")
	t_eq "every backtick in the usage text is escaped" \
		"$(printf '%s' "$_h_body" | grep -o '`' | count_lines)" \
		"$(printf '%s' "$_h_body" | grep -o '\\`' | count_lines)"
	t_eq "and rendering it says nothing on stderr" \
		"$( ( usage ) 2>&1 >/dev/null | count_lines )" "0"
	t_eq "--help documents exactly the commands there are" \
		"$(printf '%s\n' "$_u" | sed -n '/^INSPECT/,/^OPTIONS/p' |
			sed -nE 's/^  ([a-z][a-z-]*)( {2,}|[<[|]| +[<[|]).*/\1/p' | LC_ALL=C sort -u)" \
		"$(t_commands_sorted)"
}

t_test_paths() {
	printf '\nPath helpers\n'
	t_eq "a Data-volume path loses its prefix" \
		"$(path_in_volume /System/Volumes/Data/Users/x/a.txt)" "/Users/x/a.txt"
	t_eq "an ordinary path is unchanged" \
		"$(path_in_volume /Users/x/a.txt)" "/Users/x/a.txt"
	t_eq "abs_path leaves absolutes alone" "$(abs_path /tmp/x)" "/tmp/x"
	mkdir -p "$T_ROOT/wtest"
	chmod 0755 "$T_ROOT/wtest"
	if path_is_user_writable "$T_ROOT/wtest"; then
		t_ok "a group-writable ancestor is detected (temp dirs are)"
	else
		t_ok "a 0755 dir under a private root is not group-writable"
	fi
	chmod 0777 "$T_ROOT/wtest"
	t_true path_is_user_writable "$T_ROOT/wtest"
}

t_test_fs_snapshots() {
	printf '\nLocal snapshots\n'
	if [ "${T_WITH_SNAPSHOTS:-0}" != "1" ]; then
		t_skip "taking a real local snapshot" "needs --run-tests --with-snapshots"
		return 0
	fi
	_sd="$(t_stub_dir):"
	PATH="${PATH#"$_sd"}"
	export PATH
	_before=$(tmutil listlocalsnapshots /System/Volumes/Data 2>/dev/null | count_match 'com.apple')
	cmd_fs_snap >/dev/null 2>&1
	_after=$(tmutil listlocalsnapshots /System/Volumes/Data 2>/dev/null | count_match 'com.apple')
	if [ "$_after" -gt "$_before" ]; then
		t_ok "a local snapshot was created"
		_new=$(tmutil listlocalsnapshots /System/Volumes/Data 2>/dev/null |
			sed -nE 's/^com\.apple\.TimeMachine\.([0-9-]+)\.local$/\1/p' | sort | tail -n 1)
		if tmutil deletelocalsnapshots "$_new" >/dev/null 2>&1; then
			t_ok "and deleted again"
		else
			t_bad "could not delete $_new" ""
		fi
	else
		t_bad "no local snapshot appeared" ""
	fi
	PATH="$(t_stub_dir):$PATH"
	export PATH
}

## REGRESSION: a Time Machine destination that is ejected has no "Mount Point:"
## line in tmutil destinationinfo. It used to be dropped on the floor, so the
## backup disk silently VANISHED from status -- hiding the one failure the
## tool exists to report. It must be listed, marked "?", with its last known
## snapshot table intact.
## Detection is not a matter of taste, and it must not double-list a disk.
## Adversarial: the stub reports TestStore at the very path registered as
## "store", so a dedup that only compares handles lists the same disk twice --
## once as store, once as teststore -- and every count, sweep and health row
## then treats one disk as two.
t_test_detection_dedup() {
	printf '\nDetection, deduplicated by target\n'
	_dd=$(locations_all)
	t_eq "the registered handle is listed once" "$(printf '%s\n' "$_dd" | awk -F'\t' '$1 == "store"' | count_lines)" "1"
	t_eq "and the same disk is not listed again under its volume name" \
		"$(printf '%s\n' "$_dd" | awk -F'\t' -v t="$T_ROOT/store" '$2 == t' | count_lines)" "1"
	t_eq "a destination that is not registered still shows up" \
		"$(printf '%s\n' "$_dd" | awk -F'\t' '$1 == "ejectedstore"' | count_lines)" "1"
	## and no config knob decides any of this. The NAME still appears -- the
	## refusal reads it through eval -- so what must be zero is any EXPANSION
	## of it. The pattern is built in two pieces so this very line, and the
	## refusal's own, cannot match themselves.
	if [ -r "$T_MYTM" ]; then
		_dd_v='\$\{?'"AUTODETECT_LOCAL_TM_BACKUPS"
		t_eq "no setting gates detection any more" "$(grep -cE "$_dd_v" "$T_MYTM")" "0"
	else
		t_skip "no setting gates detection" "not a readable checkout"
	fi
	return 0
}

t_test_ejected_destination() {
	printf '\nEjected / unattached destinations\n'
	_d=$(destinations_scan)
	t_eq "both destinations are reported, mounted or not" \
		"$(printf '%s\n' "$_d" | count_lines)" "2"
	t_match "the ejected one is present" "$_d" "EjectedStore"
	t_eq "and stands in with its conventional path" \
		"$(printf '%s\n' "$_d" | awk -F'\t' '$1 == "EjectedStore" {print $2}')" \
		"/Volumes/EjectedStore"
	t_eq "its destination ID survives, so snapshot IDs stay stable" \
		"$(printf '%s\n' "$_d" | awk -F'\t' '$1 == "EjectedStore" {print $3}')" \
		"99999999-8888-7777-6666-555555555555"

	_all=$(locations_all)
	t_match "it becomes a location" "$_all" "ejectedstore"

	## give it a remembered snapshot, as a real cache would have
	_cf=$(snapshots_cache_file)
	printf 'ejectedstore\t2026-08-20-155805\t1755698285\tzz1234\t-\t100\t200\t300\t-\tok\tData\n' | t_cache_add
	t_eq "the cache-only reader finds it without touching the disk" \
		"$(snapshots_cached_only ejectedstore | count_lines)" "1"

	_st=$(cmd_status 2>&1)
	t_match "status still lists the detached disk" "$_st" "ejectedstore"
	t_match "with its last known snapshot count" "$_st" "ejectedstore.* 1 "
	t_match "and marked as not-current" "$_st" "?"

	_ls=$(cmd_ls ejectedstore 2>&1)
	t_match "ls falls back to the remembered table" "$_ls" "2026-08-20_1558.05"
	t_match "and says why it may be out of date" "$_ls" "not attached"

	## this row HAS an ADDED figure, so a median is owed
	t_match "a location with size data still reports its median" "$_ls" "median"

	## local snapshots carry no manifest and therefore no ADDED at all:
	## the footer must stay silent rather than report a median of zero
	_lsl=$(cmd_ls local 2>&1)
	t_eq "no ADDED data -> no median claimed" \
		"$(printf '%s\n' "$_lsl" | count_match 'median')" "0"
	t_match "but the snapshots are still listed" "$_lsl" "2026-08-23"


	## REGRESSION: detached AND nothing remembered used to print NOTHING at
	## all, which reads as "this disk has no backups" -- the opposite of the
	## truth. It must say why and what to do about it.
	cache_read_checked "$_cf" 2>/dev/null | grep -v '^ejectedstore' | cache_write_checked "$_cf"
	_empty=$(cmd_ls ejectedstore 2>&1)
	t_ne "an empty answer is never silent" "$_empty" ""
	t_match "it says the disk is away" "$_empty" "not attached"
	t_match "and what to do about it" "$_empty" "refresh"

}

## REGRESSION (macado, 2026-11-30): a Network destination has NO "Mount
## Point:" line in tmutil destinationinfo, not even mid-backup, so it stood in
## as /Volumes/timeMachine -- a path that never exists -- and read "not
## attached" for good: SNAPS -, LAST -, and its snapshots were never listed,
## while Time Machine had the share and the bundle's volume mounted all along.
t_test_network_destination() {
	printf '\nA network destination resolves to the volume inside its bundle\n'
	_nd_mt="$MOUNT_TABLE_FILE"
	_nd_stub="$(t_stub_dir)/tmutil"; cp -p "$_nd_stub" "$T_ROOT/tmutil.nd"
	_nd_share="$T_ROOT/nd/.timemachine/ada/1185FAC9/timeMachine"
	_nd_vol="$T_ROOT/nd/Backups of macado"
	mkdir -p "$_nd_share/macado.sparsebundle" "$_nd_vol"
	: >"$(t_calls)"

	## macado's destinationinfo, as its look step logged it
	# shellcheck disable=SC2016  # writing a script: its $1 and $@ are the stub's own
	{
		printf '#!/bin/sh\n'
		printf 'if [ "$1" = "destinationinfo" ]; then\n'
		printf '\tprintf "====\\nName          : timeMachine\\nKind          : Network\\nURL           : smb://me@ada/timeMachine\\nID            : BBF3DE57-A480-41DD-9DEC-33A1B6C66149\\n"\n'
		printf '\texit 0\n'
		printf 'fi\n'
		printf 'exec "%s" "$@"\n' "$T_ROOT/tmutil.nd"
	} >"$_nd_stub"
	chmod 0755 "$_nd_stub"
	## and the bundle Time Machine attached from the share
	{
		printf '#!/bin/sh\n'
		printf 'printf "hdiutil %%s\\n" "$*" >>"%s"\n' "$(t_calls)"
		# shellcheck disable=SC2016  # writing a script: $1 is the STUB's argument
		printf 'if [ "$1" = "info" ]; then cat <<XEOF\n'
		printf '<?xml version="1.0" encoding="UTF-8"?>\n'
		printf '<plist version="1.0"><dict><key>images</key><array><dict>\n'
		printf '<key>image-path</key><string>%s/macado.sparsebundle</string>\n' "$_nd_share"
		printf '<key>system-entities</key><array>\n'
		printf '<dict><key>dev-entry</key><string>/dev/disk9</string></dict>\n'
		printf '<dict><key>dev-entry</key><string>/dev/disk9s1</string>\n'
		printf '<key>mount-point</key><string>%s</string></dict>\n' "$_nd_vol"
		printf '</array></dict></array></dict></plist>\n'
		printf 'XEOF\n'
		printf 'fi\n'
		printf 'exit 0\n'
	} >"$(t_stub_dir)/hdiutil"
	chmod 0755 "$(t_stub_dir)/hdiutil"
	MOUNT_TABLE_FILE="$T_ROOT/nd.table"
	{
		printf '//me@ada/timeMachine on %s (smbfs, nodev, nosuid, nobrowse)\n' "$_nd_share"
		printf '/dev/disk9s1 on %s (apfs, local, nodev, nosuid, journaled, nobrowse)\n' "$_nd_vol"
	} >"$MOUNT_TABLE_FILE"

	_nd_d=$(destinations_scan)
	t_eq "it resolves to the volume inside its attached bundle" \
		"$(printf '%s\n' "$_nd_d" | awk -F'\t' '$1 == "timeMachine" {print $2}')" "$_nd_vol"
	t_eq "and keeps its destination ID" \
		"$(printf '%s\n' "$_nd_d" | awk -F'\t' '$1 == "timeMachine" {print $3}')" \
		"BBF3DE57-A480-41DD-9DEC-33A1B6C66149"
	locations_run_cache_drop
	t_eq "the location is that volume" \
		"$(locations_all | awk -F'\t' '$1 == "timemachine" {print $2}')" "$_nd_vol"
	t_eq "so its snapshots are listed" "$(snap_names timemachine | count_lines)" "2"
	t_eq "and nothing was attached for it" "$(grep -c 'hdiutil attach' "$(t_calls)")" "0"

	## the share mounted, the bundle not attached: no volume to read yet
	printf '//me@ada/timeMachine on %s (smbfs, nodev, nosuid, nobrowse)\n' "$_nd_share" >"$MOUNT_TABLE_FILE"
	rm -f "$(t_stub_dir)/hdiutil"
	t_eq "with the bundle not attached it stands in by its name" \
		"$(destinations_scan | awk -F'\t' '$1 == "timeMachine" {print $2}')" "/Volumes/timeMachine"
	## nothing mounted at all
	: >"$MOUNT_TABLE_FILE"
	t_eq "with the share not mounted it stands in by its name" \
		"$(destinations_scan | awk -F'\t' '$1 == "timeMachine" {print $2}')" "/Volumes/timeMachine"

	mv -f "$T_ROOT/tmutil.nd" "$_nd_stub"
	MOUNT_TABLE_FILE="$_nd_mt"
	locations_run_cache_drop
	return 0
}

## REGRESSION: a local snapshot IS the volume root. my-tm used to mount it one
## level up and then look for <mnt>/Data/..., a path that cannot exist -- so
## every file in every local snapshot came back "absent". Silently wrong
## answers about whether a backup holds your file is the worst failure this
## tool has, so the path arithmetic is pinned here.
t_test_volume_paths() {
	printf '\nVolume paths inside a mounted snapshot\n'
	_ts=2026-08-20-155805
	t_eq "a backup snapshot has the <ts>.backup wrapper" \
		"$(snap_volume_root_at /m/base store "$_ts" Data)" \
		"/m/base/$_ts.backup/Data"
	t_eq "a local snapshot mounted one level up gets the volume appended" \
		"$(snap_volume_root_at /m/local/$_ts local "$_ts" Data)" \
		"/m/local/$_ts/Data"
	t_eq "a local snapshot mounted AT the volume root is left alone" \
		"$(snap_volume_root_at /m/local/$_ts/Data local "$_ts" Data)" \
		"/m/local/$_ts/Data"
	_exp=$(mnt_volume_path_expected local "$_ts" Data)
	t_eq "so the volume name is never doubled" \
		"$(printf '%s' "$_exp" | count_match '/Data/Data')" "0"
	t_match "and the expected path ends at the volume" "$_exp" "/Data\$"

	## REGRESSION: show advertised a browsable path even when the tree had
	## never been built, sending the reader to a directory that is not there
	_rows=$(snapshots_get store)
	_id=$(printf '%s\n' "$_rows" | head -n 1 | awk -F'\t' '{print $4}')
	if [ -n "$_id" ]; then
		_sh=$(cmd_show "$_id" 2>&1)
		t_match "an unbuilt tree says how to build it" "$_sh" "refresh"
	fi

	## REGRESSION: macOS mounts local snapshots itself, and mount reuses
	## those. It used to print our tree path regardless, sending the reader to
	## an empty directory while the files sat somewhere else entirely.
	if true; then
		_sys=/Volumes/com.apple.TimeMachine.localsnapshots/Backups.backupdb/h/2026-08-20-155805/Data
		t_eq "a system-mounted local snapshot is reported where it really is" \
			"$(snap_volume_root_at "$_sys" local 2026-08-20-155805 Data)" "$_sys"
	fi
}

## REGRESSION: without --install an ordinary user cannot create the shared root,
## so every mount failed and lookup answered "0 versions" -- indistinguishable
## from "your file was never backed up".
t_test_mount_root_fallback() {
	printf '\nMount root without --install\n'
	_saved="$MOUNT_ROOT"
	MOUNT_ROOT="$T_ROOT/mount"
	t_eq "a writable mount root is used as configured" \
		"$(mount_root_resolve)" "$T_ROOT/mount"
	mkdir -p "$T_ROOT/nowrite/mount"
	chmod 0555 "$T_ROOT/nowrite/mount"
	MOUNT_ROOT="$T_ROOT/nowrite/mount"
	t_eq "an unwritable one falls back to the per-user overlay" \
		"$(mount_root_resolve)" "$CACHE_DIR_USER/mount"
	MOUNT_ROOT="$T_ROOT/nowrite/mount/cannot/be/made"
	t_eq "and so does one that cannot be created" \
		"$(mount_root_resolve)" "$CACHE_DIR_USER/mount"
	chmod 0755 "$T_ROOT/nowrite/mount"
	MOUNT_ROOT="$_saved"
}

## REGRESSION: a recorded stat is a permanent fact only if my-tm looked in the
## right place. When a path bug recorded false absences, they were served
## forever without ever being re-checked.
t_test_version_store_generation() {
	printf '\nVersion store generation\n'
	_f=$(vs_file)
	need_dir "$(dirname "$_f")"
	printf 'store\t2026-08-20-155805\t/x/y.txt\t-\t-\t-\n' >"$_f"
	printf '1\n' >"$(dirname "$_f")/versions.gen"
	t_eq "a row from an older generation is not trusted" \
		"$(vs_lookup store 2026-08-20-155805 /x/y.txt >/dev/null 2>&1 && echo served || echo discarded)" \
		"discarded"
	t_eq "the stale store file is gone" "$([ -f "$_f" ] && echo present || echo gone)" "gone"
	printf '2026-08-20-155805\t/x/y.txt\t111\t222\t333\n' | vs_put store
	t_eq "a freshly written store carries the current generation" \
		"$(cat "$(dirname "$_f")/versions.gen" 2>/dev/null)" "$VS_GENERATION"
	t_eq "and its rows are served again" \
		"$(vs_lookup store 2026-08-20-155805 /x/y.txt)" "$(printf '111\t222\t333')"
	rm -f "$_f"
}

## REGRESSION: local snapshots are purgeable -- macOS deletes them at any age.
## A cached list produced mounts of snapshots that no longer existed.
## Commands that change a store re-read THAT store. Adversarial: rm, thin,
## backup and refresh must each keep the last known table of a disk that is
## away (nothing can read it again until the disk is back), and still drop the
## stale table of the store they changed. Nothing is deleted: tmutil and
## diskutil are the stubs, and the test refuses to run without them.
t_test_commands_keep_other_tables() {
	printf '\nCommands re-read only the store they changed\n'
	case "$(command -v tmutil)" in
		"$(t_stub_dir)"/*) : ;;
		*) t_skip "commands keep other tables" "tmutil is not the stub"; return 0 ;;
	esac
	_ck_cf=$(snapshots_cache_file)
	_ck_lf="$T_ROOT/cache/locations.tsv"
	cp -p "$_ck_lf" "$T_ROOT/locations.ck"
	## no ssh fixture: resolving an ID and refresh read every location
	awk -F'\t' '$1 != "remote"' "$T_ROOT/locations.ck" >"$_ck_lf"
	## refresh also drops the version store; put it back afterwards
	for _ck_d in "$T_ROOT/cache" "$T_ROOT/ucache"; do
		[ -f "$_ck_d/index/versions.tsv" ] && cp -p "$_ck_d/index/versions.tsv" "$_ck_d/index/versions.tsv.ck"
	done
	_ck_away() {
		snapshots_cache_drop awaydisk
		printf 'awaydisk\t2026-01-01-000000\t1767225600\taway01\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add
	}
	_ck_count() {
		cache_read_checked "$_ck_cf" 2>/dev/null | awk -F'\t' -v l="$1" '$1 == l { n++ } END { print n + 0 }'
	}

	## rm <ID> go, as root: is_root answers yes inside the subshell only
	_ck_id=$(snapshots_get store 2>/dev/null | head -n 1 | awk -F'\t' '{print $4}')
	if [ -n "$_ck_id" ]; then
		_ck_away
		# shellcheck disable=SC2329  # the redefinition is what makes it run as root
		( is_root() { return 0; }; cmd_rm "$_ck_id" go ) >/dev/null 2>&1
		t_eq "rm go keeps the away disk's table" "$(_ck_count awaydisk)" "1"
		t_eq "and drops the table of the store it deleted from" "$(_ck_count store)" "0"
	else
		t_skip "rm go keeps other tables" "no snapshots enumerated from the stub"
	fi

	## thin <LOCATION> <POLICY> go
	snapshots_get store >/dev/null 2>&1
	_ck_away
	cmd_thin store "*:none" go >/dev/null 2>&1
	t_eq "thin go keeps the away disk's table" "$(_ck_count awaydisk)" "1"
	t_eq "and drops the table of the store it thinned" "$(_ck_count store)" "0"

	## backup start: the disk just backed up is re-read before POST_BACKUP
	printf 'testvol\t/Volumes/TestVol\t\n' >>"$_ck_lf"
	printf 'testvol\t2025-01-01-000000\t1735689600\tstale1\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add
	_ck_away
	## a subshell on purpose: cmd_backup's EXIT trap ends it, and these settings
	## must not outlive it
	# shellcheck disable=SC2030  # the changes are meant to stay in the subshell
	( is_root() { return 0; }
	  LOCKFILE="$T_ROOT/backup.lock"; BACKUP_VOLUME="TestVol"; unset BACKUP_VOLUME_RESOLVED
	  POST_BACKUP_DEFAULT="none"; NOTIFY_BEGIN=0; NOTIFY_END=0; NO_EJECT_FLAGFILE="$T_ROOT/no-eject.ck"
	  cmd_backup start ) >/dev/null 2>&1
	t_eq "backup keeps the away disk's table" "$(_ck_count awaydisk)" "1"
	t_eq "and drops the stale table of the disk it backed up" "$(_ck_count testvol)" "0"

	## refresh <LOCATION>, then refresh, with the away disk registered
	printf 'awaydisk\t%s/gone-disk\t\n' "$T_ROOT" >>"$_ck_lf"
	_ck_away
	( tm_refresh() { :; }; cmd_refresh store ) >/dev/null 2>&1
	t_eq "refresh store keeps the away disk's table" "$(_ck_count awaydisk)" "1"
	_ck_away
	( tm_refresh() { :; }; cmd_refresh ) >/dev/null 2>&1
	t_eq "refresh keeps the away disk's table" "$(_ck_count awaydisk)" "1"

	mv -f "$T_ROOT/locations.ck" "$_ck_lf"
	snapshots_cache_drop awaydisk
	snapshots_cache_drop testvol
	for _ck_d in "$T_ROOT/cache" "$T_ROOT/ucache"; do
		[ -f "$_ck_d/index/versions.tsv.ck" ] && mv -f "$_ck_d/index/versions.tsv.ck" "$_ck_d/index/versions.tsv"
	done
	rm -f "$T_ROOT/backup.lock" "$T_ROOT/no-eject.ck"
	return 0
}

## The maintenance daemon re-reads what changed. Adversarial: a run must not
## throw away the last known table of a disk that is away (nothing can read it
## again until the disk is back), must not rebuild local when no local snapshot
## changed, and must rebuild it when one did.
t_test_maintenance_keeps_other_tables() {
	printf '\nThe maintenance daemon re-reads only what changed\n'
	_mk_cf=$(snapshots_cache_file)
	_mk_log="$T_ROOT/refreshed.log"
	rm -f "$(cache_write_dir)"/.manifest.* "$_mk_log"
	printf 'awaydisk\t2026-01-01-000000\t1767225600\taway01\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add

	## record which trees get rebuilt, without building them
	( tm_refresh_loc() { printf '%s\n' "$1" >>"$_mk_log"; }; maint_refresh_trees ) >/dev/null 2>&1
	t_eq "the first run rebuilds local" "$(awk '$0 == "local" { n++ } END { print n + 0 }' "$_mk_log")" "1"
	t_eq "and keeps the table of a disk that is away" \
		"$(cache_read_checked "$_mk_cf" 2>/dev/null | count_match 'away01')" "1"

	: >"$_mk_log"
	# shellcheck disable=SC2329  # overrides my-tm's now_epoch, which maint_refresh_trees calls
	( now_epoch() { echo $(( $(date '+%s') + 120 )); }
	  tm_refresh_loc() { printf '%s\n' "$1" >>"$_mk_log"; }; maint_refresh_trees ) >/dev/null 2>&1
	t_eq "a second run with no new local snapshot does not rebuild local" \
		"$(awk '$0 == "local" { n++ } END { print n + 0 }' "$_mk_log")" "0"

	## a local snapshot appears, one more daemon interval later
	_mk_stub="$(t_stub_dir)/tmutil"
	cp -p "$_mk_stub" "$T_ROOT/tmutil.orig"
	# shellcheck disable=SC2016  # writing a script: its $1 and $@ are the stub's own
	{
		printf '#!/bin/sh\n'
		printf 'if [ "$1" = "listlocalsnapshots" ]; then\n'
		printf '\t"%s" "$@"\n' "$T_ROOT/tmutil.orig"
		printf '\tprintf "com.apple.TimeMachine.2026-08-24-010101.local\\n"\n'
		printf '\texit 0\n'
		printf 'fi\n'
		printf 'exec "%s" "$@"\n' "$T_ROOT/tmutil.orig"
	} >"$_mk_stub"
	chmod 0755 "$_mk_stub"
	: >"$_mk_log"
	# shellcheck disable=SC2329  # overrides my-tm's now_epoch, which maint_refresh_trees calls
	( now_epoch() { echo $(( $(date '+%s') + 240 )); }
	  tm_refresh_loc() { printf '%s\n' "$1" >>"$_mk_log"; }; maint_refresh_trees ) >/dev/null 2>&1
	t_eq "a new local snapshot makes the next run rebuild local" \
		"$(awk '$0 == "local" { n++ } END { print n + 0 }' "$_mk_log")" "1"
	t_eq "and the away disk's table is still there" \
		"$(cache_read_checked "$_mk_cf" 2>/dev/null | count_match 'away01')" "1"

	mv -f "$T_ROOT/tmutil.orig" "$_mk_stub"
	rm -f "$_mk_log" "$(cache_write_dir)"/.manifest.*
}

t_test_local_list_never_cached() {
	printf '\nLocal snapshot list is never served from cache\n'
	_cf=$(snapshots_cache_file)
	snapshots_get local >/dev/null 2>&1
	printf 'local\t1999-01-01-000000\t915148800\tgone01\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add
	_rows=$(snapshots_get local)
	t_eq "a snapshot macOS no longer lists is not reported" \
		"$(printf '%s\n' "$_rows" | count_match '1999-01-01')" "0"
	t_match "while the live ones still are" "$_rows" "2026-08-23"
}

## REGRESSION: a destination that is attached but NOT mounted was skipped in
## silence, so my-tm answered "no backups" about a disk that was sitting right
## there. It is mounted, used, and put back exactly as it was found -- and
## anything that was already mounted is never touched.
t_test_auto_mount_destinations() {
	printf '\nAttached but unmounted destinations\n'
	_saved="$AUTO_MOUNT_DESTINATIONS"
	_savedv="$TRANSIENT_VOLUMES"
	TRANSIENT_VOLUMES="$T_ROOT/volumes.list"
	rm -f "$TRANSIENT_VOLUMES"

	t_eq "an unmounted volume is recognised" "$(volume_state UnmountedStore)" "unmounted"
	t_eq "a mounted one is recognised"       "$(volume_state MountedStore)"   "mounted"
	t_eq "an absent one is recognised"       "$(volume_state NoSuchThing)"    "absent"

	## a location pointing at a volume that is attached but not mounted
	printf 'unmounted\t/Volumes/UnmountedStore\t\n' >>"$T_ROOT/cache/locations.tsv"
	AUTO_MOUNT_DESTINATIONS=1
	: >"$(t_calls)"
	loc_open unmounted >/dev/null 2>&1
	t_eq "it is mounted" "$(count_match 'diskutil mount UnmountedStore' < "$(t_calls)")" "1"
	t_eq "and remembered as ours to put back" \
		"$(count_match 'UnmountedStore' < "$TRANSIENT_VOLUMES")" "1"

	: >"$(t_calls)"
	cleanup_volumes >/dev/null 2>&1
	t_eq "and unmounted again when the command is done" \
		"$(count_match 'diskutil unmount UnmountedStore' < "$(t_calls)")" "1"
	t_eq "the list is cleared" "$([ -f "$TRANSIENT_VOLUMES" ] && echo left || echo gone)" "gone"

	## the important half: what we did NOT mount, we must NOT unmount
	printf 'alreadyup\t/Volumes/MountedStore\t\n' >>"$T_ROOT/cache/locations.tsv"
	: >"$(t_calls)"
	loc_open alreadyup >/dev/null 2>&1
	t_eq "an already-mounted destination is not touched" \
		"$(count_match 'diskutil mount' < "$(t_calls)")" "0"
	t_eq "and never recorded for unmounting" \
		"$([ -f "$TRANSIENT_VOLUMES" ] && echo recorded || echo clean)" "clean"

	## and it stays off when it is switched off
	AUTO_MOUNT_DESTINATIONS=0
	: >"$(t_calls)"
	loc_open unmounted >/dev/null 2>&1
	t_eq "AUTO_MOUNT_DESTINATIONS=0 mounts nothing" \
		"$(count_match 'diskutil mount' < "$(t_calls)")" "0"

	grep -vE '^(unmounted|alreadyup)\t' "$T_ROOT/cache/locations.tsv" \
		>"$T_ROOT/cache/l.tmp" && mv "$T_ROOT/cache/l.tmp" "$T_ROOT/cache/locations.tsv"
	rm -f "$TRANSIENT_VOLUMES"
	AUTO_MOUNT_DESTINATIONS="$_saved"
	TRANSIENT_VOLUMES="$_savedv"
}

## REGRESSION: tmutil verifychecksums prints nothing when a file is intact, so
## verify used to produce no output whatsoever -- a clean bill of health and
## a check that never ran looked exactly alike.
t_test_verify_reports() {
	printf '\nChecksum verification always reports\n'
	_f="$T_ROOT/vfy_good.txt"; : >"$_f"
	_out=$( ( cmd_verify_report_probe "$_f" ) 2>&1 )
	t_match "a clean verify says so" "$_out" "no problems"
	_bad="$T_ROOT/BADSUM.txt"; : >"$_bad"
	_out=$( ( cmd_verify_report_probe "$_bad" ) 2>&1 )
	t_match "a problem is surfaced" "$_out" "problem"
	t_match "and the offending line is shown" "$_out" "!"
}

## the reporting half of verify, without needing a real snapshot to mount
cmd_verify_report_probe() {
	_probs=0; _checked=0
	for _p in "$@"; do
		[ -e "$_p" ] || continue
		_checked=$(( _checked + 1 ))
		_out=$(tmutil verifychecksums "$_p" 2>&1)
		if [ -n "$_out" ]; then
			printf '%s\n' "$_out"
			_probs=$(( _probs + $(printf '%s\n' "$_out" | count_lines) ))
		fi
	done
	if [ "$_probs" -eq 0 ]; then
		note "$_checked path(s) verified against the checksums stored at backup time: no problems"
	else
		note "$_probs problem(s) reported -- ! is a mismatch, ? an unusable stored checksum"
	fi
	return 0
}

## REGRESSION: locate.mklocatedb and locate.concatdb live in /usr/libexec and
## are NOT on PATH. my-tm called them by bare name, so every index run exited
## 127 per snapshot and built an empty index while reporting success.
t_test_locate_toolchain() {
	printf '\nlocate toolchain\n'
	_mk=$(locate_tool locate.mklocatedb) || _mk=""
	if [ -z "$_mk" ]; then
		t_skip "locate.mklocatedb" "not present on this system"
		return 0
	fi
	t_true test -x "$_mk"
	t_eq "a missing tool is reported, not invented" \
		"$(locate_tool no.such.tool.here >/dev/null 2>&1 && echo found || echo missing)" "missing"

	## and the primitive actually works end to end, through the resolver
	case "$_mk" in
		/usr/libexec/*)
			_db="$T_ROOT/t.db"
			printf '/a/one.txt\n/a/two.pdf\n' | LC_ALL=C sort | "$_mk" >"$_db" 2>/dev/null
			t_true test -s "$_db"
			t_eq "a glob query finds the right path" \
				"$(locate -d "$_db" '*.pdf' 2>/dev/null)" "/a/two.pdf"
			;;
		*) t_skip "index build through the real tool" "a stub is on PATH" ;;
	esac
}

## REGRESSION: an index run marks its mount exempt from the sweep. A killed
## indexer (kill -9 cannot be trapped) left that exemption in place forever,
## pinning a snapshot against Time Machine's thinning for good.
t_test_indexer_exemption_expires() {
	printf '\nIndexer exemption dies with its process\n'
	## a pid that has certainly exited: started and reaped right here
	( exit 0 ) & _dead=$!
	wait "$_dead" 2>/dev/null

	t_true indexer_still_running "indexer" "$$"
	t_eq "a dead indexer is no longer exempt" \
		"$(indexer_still_running "indexer" "$_dead" && echo exempt || echo swept)" "swept"
	t_eq "an indexer record with no pid is not exempt" \
		"$(indexer_still_running "indexer" "" && echo exempt || echo swept)" "swept"
	t_eq "an ordinary transient mount is never exempt" \
		"$(indexer_still_running "transient" "$$" && echo exempt || echo swept)" "swept"
	t_eq "and neither is an unflagged one" \
		"$(indexer_still_running "" "$$" && echo exempt || echo swept)" "swept"
}

## REGRESSION: the collapse used to key on inode+size+mtime, on the assumption
## that an unchanged file keeps its inode across snapshots. It does not: on a
## network sparsebundle a file untouched since 2020 had a different inode in
## every one of 100 snapshots, so my-tm reported 100 distinct versions of a
## file that had never changed.
t_test_lookup_collapse() {
	printf '\nCollapsing identical versions\n'
	_in="$T_ROOT/collapse.in"
	## same size+mtime, different inode every time -- one version, not three
	{
		printf '2026-08-03-000000\t300\tc3\t1072655\t14\t1584627176\n'
		printf '2026-08-02-000000\t200\tb2\t5206697\t14\t1584627176\n'
		printf '2026-08-01-000000\t100\ta1\t6410596\t14\t1584627176\n'
	} >"$_in"
	t_eq "an unchanged file is one version, whatever the inode says" \
		"$(lookup_collapse <"$_in" | count_lines)" "1"
	t_eq "and it is the newest row that is kept" \
		"$(lookup_collapse <"$_in" | head -n 1 | cut -f1)" "2026-08-03-000000"

	## a real change must still show up
	printf '2026-08-04-000000\t400\td4\t99\t22\t1584627999\n' >"$T_ROOT/c2.in"
	cat "$_in" >>"$T_ROOT/c2.in"
	t_eq "a changed size or mtime is a new version" \
		"$(lookup_collapse <"$T_ROOT/c2.in" | count_lines)" "2"

	## present -> absent -> present must not be flattened
	{
		printf '2026-08-03-000000\t300\tc3\t1\t14\t100\n'
		printf '2026-08-02-000000\t200\tb2\t-\t-\t-\n'
		printf '2026-08-01-000000\t100\ta1\t2\t14\t100\n'
	} >"$T_ROOT/c3.in"
	t_eq "a gap in the middle is kept" \
		"$(lookup_collapse <"$T_ROOT/c3.in" | count_lines)" "3"
}

## REGRESSION: the snapshot list for a mounted store was trusted for a whole
## CACHE_TTL. Time Machine adds and thins constantly, so status reported
## "newest backup 1h ago" three minutes after a backup, and offered snapshot
## IDs that had already been thinned away. For a store that is already open,
## the cached set is checked against reality instead of trusted.
t_test_snapshot_set_is_validated() {
	printf '\nCached snapshot set is checked against the store\n'
	_cf=$(snapshots_cache_file)
	snapshots_get store >/dev/null 2>&1
	_before=$(snapshots_get store | count_lines)
	t_ne "the fixture store has snapshots" "$_before" "0"

	## a snapshot the store does not have (thinned away since the scan)
	printf 'store\t1999-12-31-235959\t946684799\tgone99\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add
	_rows=$(snapshots_get store)
	t_eq "a snapshot that is no longer there is not offered" \
		"$(printf '%s\n' "$_rows" | count_match '1999-12-31')" "0"
	t_eq "and the real ones are still listed" \
		"$(printf '%s\n' "$_rows" | count_lines)" "$_before"

	## status says how old its picture is, rather than implying it is current
	t_match "the footer dates the scan" "$(cmd_status 2>&1)" "scanned .* ago"
}

## Opt-in indexing. Adversarial where it counts: AUTO_INDEX_TM_BACKUP_DISKS
## must never override an explicit no-index (or the opt-out silently undoes
## itself on the next run); rm-index must take ONLY its own location's files,
## never a neighbour's; no-index must delete nothing at all; and opting in a
## location that DETECTION found must leave a row behind, or the choice is
## forgotten the moment the command ends.
t_test_opt_in_indexing() {
	printf '\nIndexing is opted into, never assumed\n'
	_oi_a="${AUTO_INDEX_TM_BACKUP_DISKS:-0}"
	_oi_save=$(cat "$T_ROOT/cache/locations.tsv")
	_oi_d=$(index_dir); mkdir -p "$_oi_d"

	_oi_three() {
		printf '%s %s %s' \
			"$( ( loc_indexes store ) && echo yes || echo no)" \
			"$( ( loc_indexes local ) && echo yes || echo no)" \
			"$( ( loc_indexes remote ) && echo yes || echo no)"
	}
	AUTO_INDEX_TM_BACKUP_DISKS=0
	t_eq "nothing is indexed by default" "$(_oi_three)" "no no no"
	AUTO_INDEX_TM_BACKUP_DISKS=1
	t_eq "the setting covers this Mac's backup disks, and only those" \
		"$(_oi_three)" "yes no no"

	## an explicit choice beats the setting, in BOTH directions
	loc_set_index store 0
	t_eq "no-index wins over the setting being on" \
		"$( ( loc_indexes store ) && echo yes || echo no)" "no"
	AUTO_INDEX_TM_BACKUP_DISKS=0
	loc_set_index store 1
	t_eq "and index wins over it being off" \
		"$( ( loc_indexes store ) && echo yes || echo no)" "yes"
	t_eq "the rewritten row keeps its target, and no row is lost" \
		"$(loc_line store) [$(locations_registered | count_lines)]" \
		"$(printf 'store\t%s\t\t1' "$T_ROOT/store") [2]"

	## a location only DETECTION knows about has no row at all until now
	_oi_det=$(locations_all | awk -F'\t' \
		'$1 != "store" && $1 != "remote" && $1 != "local" && !f {print $1; f = 1}')
	if [ -n "$_oi_det" ]; then
		_oi_n=$(locations_registered | count_lines)
		loc_set_index "$_oi_det" 1
		t_eq "opting a DETECTED location in leaves a row behind" \
			"$(locations_registered | awk -F'\t' -v h="$_oi_det" '$1 == h' | count_lines) of $(locations_registered | count_lines)" \
			"1 of $(( _oi_n + 1 ))"
		loc_set_index "$_oi_det" 0
	else
		t_skip "a detected location gains a row" "none detected in the fixture"
	fi

	## the table and its footer
	_oi_st=$(cmd_status 2>/dev/null)
	t_eq "the table has an INDEXED column, covered/total for the opted-in one and no for the rest" \
		"$(printf '%s\n' "$_oi_st" | awk '$1 == "store" || $1 == "local" {print $(NF-2)}' | tr '\n' '|')" \
		"0/$(snapshots_get store | count_lines)|no|"
	t_eq "the footer says how to opt in AND how to opt out" \
		"$(printf '%s\n' "$_oi_st" | count_match 'not indexed (so') $(printf '%s\n' "$_oi_st" | count_match 'no-index <LOCATION> stops')" \
		"1 1"

	## fake index artefacts for two locations: one to remove, one that must survive
	: >"$_oi_d/store.db"; : >"$_oi_d/store.inc.00.db"
	printf '2026-01-01-000000\n' >"$_oi_d/store.covered"
	mkdir -p "$(vs_dir store)"; : >"$(vs_dir store)/rows.tsv"
	: >"$_oi_d/remote.db"; printf '2026-01-01-000000\n' >"$_oi_d/remote.covered"

	cmd_no_index store >/dev/null 2>&1
	t_eq "no-index stops it and deletes nothing" \
		"$( ( loc_indexes store ) && echo yes || echo no) $([ -f "$_oi_d/store.db" ] && echo kept || echo gone)" \
		"no kept"

	loc_set_index store 1
	cmd_rm_index store >/dev/null 2>&1
	t_eq "rm-index stops it and deletes ITS files, not the neighbour's" \
		"$( ( loc_indexes store ) && echo yes || echo no) store:$(find "$_oi_d" -maxdepth 1 -name 'store.*' 2>/dev/null | count_lines) remote:$(find "$_oi_d" -maxdepth 1 -name 'remote.*' 2>/dev/null | count_lines)" \
		"no store:0 remote:2"

	## with nothing opted in, neither the footer nor index offers to keep going
	_oi_st2=$(cmd_status 2>/dev/null)
	t_eq "the footer then offers only the way in" \
		"$(printf '%s\n' "$_oi_st2" | count_match 'not indexed (so') $(printf '%s\n' "$_oi_st2" | count_match 'no-index <LOCATION> stops')" \
		"1 0"
	t_eq "and index with no argument indexes nothing, saying why" \
		"$( ( cmd_index ) 2>&1 | count_match 'nothing is indexed')" "1"

	rm -f "$_oi_d/remote.db" "$_oi_d/remote.covered"
	printf '%s\n' "$_oi_save" | cache_write_locations
	AUTO_INDEX_TM_BACKUP_DISKS="$_oi_a"
}

## When an index is updated. Adversarial: covering SOME snapshots must never
## read as covering the newest (or a new backup is silently never indexed);
## being up to date must read as nothing to do (or every maintenance run walks
## the store again); an index must never start while Time Machine is working on
## the same disk, because the walk pins a snapshot and its thinning would block
## on it; and the interval must not hold back a location Time Machine itself
## paces.
t_test_index_timing() {
	printf '\nAn index is updated when there is a backup it has not seen\n'
	_it_a="${AUTO_INDEX_TM_BACKUP_DISKS:-0}"
	_it_save=$(cat "$T_ROOT/cache/locations.tsv")
	mkdir -p "$(index_dir)"
	loc_set_index store 1

	_it_new=$(snap_names store | tail -n 1)
	_it_old=$(snap_names store | head -n 1)
	t_ne "the fixture store has more than one snapshot" "$_it_old" "$_it_new"

	rm -f "$(index_covered_file store)"
	t_eq "a location whose index has nothing is a location to index" \
		"$( ( index_has_new store ) && echo new || echo none)" "new"

	printf '%s\n' "$_it_old" >"$(index_covered_file store)"
	t_eq "covering an OLDER backup does not count as covering the newest" \
		"$( ( index_has_new store ) && echo new || echo none)" "new"

	printf '%s\n' "$_it_new" >"$(index_covered_file store)"
	t_eq "covering the newest one does, so a second run finds nothing to do" \
		"$( ( index_has_new store ) && echo new || echo none)" "none"

	## opted out beats everything else that might make it look due
	rm -f "$(index_covered_file store)"
	loc_set_index store 0
	t_eq "a location that is not indexed is never due" \
		"$( ( index_has_new store ) && echo new || echo none)" "none"
	loc_set_index store 1

	# shellcheck disable=SC2329  # these override my-tm's own, for index_is_due
	t_eq "never while Time Machine is working on the same disk" \
		"$( ( tm_backup_running() { return 0; }; index_is_due store ) && echo due || echo not)" "not"

	# shellcheck disable=SC2329  # ditto
	t_eq "with AutoBackup on, a finished run is the trigger and the interval is not asked" \
		"$( ( tm_backup_running() { return 1; }; tm_autobackup_on() { return 0; }
		      INDEX_INTERVAL_DEFAULT="99d"; index_is_due store ) && echo due || echo not)" "due"

	## the .covered file was just written, so its mtime is "now"
	printf '%s\n' "$_it_old" >"$(index_covered_file store)"
	# shellcheck disable=SC2329  # ditto
	t_eq "with AutoBackup off, INDEX_INTERVAL holds it back" \
		"$( ( tm_backup_running() { return 1; }; tm_autobackup_on() { return 1; }
		      INDEX_INTERVAL_DEFAULT="99d"; index_is_due store ) && echo due || echo not)" "not"
	# shellcheck disable=SC2329,SC2034  # ditto, plus a clock two minutes ahead
	t_eq "and lets it through once the interval has passed" \
		"$( ( tm_backup_running() { return 1; }; tm_autobackup_on() { return 1; }
		      now_epoch() { printf '%s\n' "$(( $(date +%s) + 120 ))"; }
		      INDEX_INTERVAL_DEFAULT="60s"; index_is_due store ) && echo due || echo not)" "due"

	## the wiring, which is what makes any of the above happen on its own
	## the CALL, not the comment above it that also names the function
	# shellcheck disable=SC2016  # the literal source text is matched, not a variable
	t_eq "the maintenance daemon asks before it indexes" \
		"$(sed -n '/^cmd_maintenance() {$/,/^}$/p' "$T_MYTM" | count_match '( index_is_due "$_mi" )')" "1"
	## the LAST do_post_backup in cmd_backup is the one that parks the disk;
	## the index walk needs it still spinning, so it has to come first
	_it_body=$(sed -n '/^cmd_backup() {$/,/^}$/p' "$T_MYTM")
	t_eq "a backup indexes before it parks the disk" \
		"$(printf '%s\n' "$_it_body" | awk '/index_has_new/ {i = NR} /do_post_backup/ {p = NR}
			END {print (i && p && i < p) ? "before" : "after"}')" "before"

	rm -f "$(index_covered_file store)"
	printf '%s\n' "$_it_save" | cache_write_locations
	AUTO_INDEX_TM_BACKUP_DISKS="$_it_a"
}

## A walk asked for by hand WAITS for a running backup instead of skipping it.
## Adversarial: a wait that never ends is worse than no wait at all, so the
## cases that matter are the ones where the backup does not stop -- it must
## give up naming the key that governs it -- and where it stops while nobody
## is looking, which must resume the walk rather than sit there. And a wait
## nobody was told about is the bug the feature exists to fix: the line has to
## say a backup is running AND that Ctrl-C is safe.
t_test_index_waits_out_a_backup() {
	printf '\nA hand-run --all walk waits for a Time Machine backup\n'
	_iw_d=$(mktemp -d "$T_ROOT/iwb.XXXXXX")

	## no backup: not a word, and no waiting
	t_eq "with no backup running it says nothing and walks straight on" \
		"$( ( tm_backup_running() { return 1; }
		      index_wait_for_backup horse ) 2>&1 | count_lines)" "0"

	## a backup that ends after two looks
	printf '2\n' >"$_iw_d/left"
	_iw_out=$( ( INDEX_BACKUP_POLL="1s"; INDEX_BACKUP_MAX_WAIT="60s"
		tm_backup_running() {
			_n=$(cat "$_iw_d/left")
			[ "$_n" -le 0 ] && return 1
			printf '%s\n' "$(( _n - 1 ))" >"$_iw_d/left"
			return 0
		}
		index_wait_for_backup horse ) 2>&1 )
	t_eq "it says a Time Machine backup is running" \
		"$(printf '%s\n' "$_iw_out" | count_match 'a Time Machine backup is running')" "1"
	t_eq "...and that Ctrl-C is safe" \
		"$(printf '%s\n' "$_iw_out" | count_match 'Ctrl-C is safe')" "1"
	t_eq "...and it walks on by itself once the backup has finished" \
		"$(printf '%s\n' "$_iw_out" | count_match 'walking on')" "1"

	## a backup that never ends: patience has a bound, and it names the key
	_iw_slow=$( ( INDEX_BACKUP_POLL="1s"; INDEX_BACKUP_MAX_WAIT="1s"
		tm_backup_running() { return 0; }
		index_wait_for_backup horse ) 2>&1 )
	t_eq "a backup that never finishes ends the run, naming the key to raise" \
		"$(printf '%s\n' "$_iw_slow" | count_match 'INDEX_BACKUP_MAX_WAIT')" "1"

	## ...but that bound is OPT-IN. The default waits a backup out, however
	## long it takes: ending an overnight walk because the thing it waits for
	## is still happening is the failure this default exists to prevent.
	( INDEX_BACKUP_POLL="1s"; INDEX_BACKUP_MAX_WAIT="none"
	  # shellcheck disable=SC2329  # called by index_wait_for_backup
	  tm_backup_running() { return 0; }
	  index_wait_for_backup horse ) >/dev/null 2>&1 &
	_iw_bg=$!
	sleep 2
	t_eq "with none a backup that runs on leaves it waiting, not gone" \
		"$(kill -0 "$_iw_bg" 2>/dev/null && echo waiting || echo gone)" "waiting"
	kill "$_iw_bg" 2>/dev/null; wait "$_iw_bg" 2>/dev/null

	## a value that is not a duration is read as none, never guessed at
	printf '2\n' >"$_iw_d/left2"
	_iw_junk=$( ( INDEX_BACKUP_POLL="1s"; INDEX_BACKUP_MAX_WAIT="whenever"
		# shellcheck disable=SC2329
		tm_backup_running() {
			_n=$(cat "$_iw_d/left2")
			[ "$_n" -le 0 ] && return 1
			printf '%s\n' "$(( _n - 1 ))" >"$_iw_d/left2"
			return 0
		}
		index_wait_for_backup horse ) 2>&1 )
	t_eq "...and a value that is not a duration bounds nothing either" \
		"$(printf '%s\n' "$_iw_junk" | count_match 'INDEX_BACKUP_MAX_WAIT')" "0"
	t_eq "...it just waits, then walks on" \
		"$(printf '%s\n' "$_iw_junk" | count_match 'walking on')" "1"

	## the waiter is wired into the --all walk, and ONLY there: the baseline
	## walk is two snapshots, and the post-backup one runs on purpose while
	## the disk is still spinning
	_iw_body=$(sed -n '/^cmd_index() {$/,/^}$/p' "$T_MYTM")
	# shellcheck disable=SC2016  # the source line is matched literally, not expanded
	t_eq "the --all walk calls it before each snapshot" \
		"$(printf '%s\n' "$_iw_body" | count_match 'index_wait_for_backup "$_h"')" "1"
	# shellcheck disable=SC2016  # same: this is the text of the guard in cmd_index
	t_eq "...guarded by --all" \
		"$(printf '%s\n' "$_iw_body" | count_match '[ "$OPT_ALL" = "1" ] && index_wait_for_backup')" "1"
}

## A health nobody is watching, and how long an attach talks for.
## Adversarial: the notification must NAME the problem, since a count is
## nothing anyone can act on; a failure must get through even with warnings
## switched off; a run in a terminal must notify nothing, because the person
## is already reading it; and a clean run must not be an event at all.
t_test_headless_health_notifies() {
	printf '\nA health run nobody is watching says so where it will be seen\n'
	_hn_nc="$NOTIFY_CMD"; _hn_w="${HEADLESS_NOTIFY_HEALTH_WARNINGS:-1}"
	## this test checks the NOTIFY_CMD path itself, through its own stub, so
	## the suite-wide switch is lifted for it and put back after
	_hn_sw="${MY_TM_NOTIFY_LOG:-}"; unset MY_TM_NOTIFY_LOG
	_hn_log="$T_ROOT/notify.hn.log"
	NOTIFY_CMD="$T_ROOT/notify.sh"
	# shellcheck disable=SC2016  # writing a script: $2 is the STUB's argument
	{ printf '#!/bin/sh\n'; printf 'printf "%%s\\n" "$2" >>"%s"\n' "$_hn_log"; } >"$NOTIFY_CMD"
	chmod 0755 "$NOTIFY_CMD"

	: >"$_hn_log"
	# shellcheck disable=SC2329  # overrides my-tm's own, for this one call
	( health_is_headless() { return 0; }
	  HEALTH_RC=2; HEALTH_PROBLEMS=3
	  HEALTH_FIRST_FAIL="store: newest backup is 9d old"
	  health_notify_headless )
	t_eq "a failure is notified, named, with the rest counted -- and where to see them" \
		"$(count_match "store: newest backup is 9d old (+2 more: $US health)" <"$_hn_log") of $(count_lines <"$_hn_log")" \
		"1 of 1"

	: >"$_hn_log"
	# shellcheck disable=SC2329  # ditto
	( health_is_headless() { return 0; }
	  HEALTH_RC=1; HEALTH_PROBLEMS=1; HEALTH_FIRST_WARN="store: 4% free"
	  HEADLESS_NOTIFY_HEALTH_WARNINGS=1; health_notify_headless )
	t_eq "a lone warning is notified by default, with nothing to add" \
		"$(count_match 'store: 4% free' <"$_hn_log") $(count_match 'more)' <"$_hn_log")" "1 0"

	: >"$_hn_log"
	# shellcheck disable=SC2329  # ditto
	( health_is_headless() { return 0; }
	  HEALTH_RC=1; HEALTH_PROBLEMS=1; HEALTH_FIRST_WARN="store: 4% free"
	  HEADLESS_NOTIFY_HEALTH_WARNINGS=0; health_notify_headless )
	t_eq "and not when HEADLESS_NOTIFY_HEALTH_WARNINGS=0" "$(count_lines <"$_hn_log")" "0"

	: >"$_hn_log"
	# shellcheck disable=SC2329  # ditto
	( health_is_headless() { return 0; }
	  HEALTH_RC=2; HEALTH_PROBLEMS=1; HEALTH_FIRST_FAIL="store: unreadable"
	  HEADLESS_NOTIFY_HEALTH_WARNINGS=0; health_notify_headless )
	t_eq "a FAILURE gets through even then" "$(count_match 'store: unreadable' <"$_hn_log")" "1"

	: >"$_hn_log"
	# shellcheck disable=SC2329  # ditto -- this one says a person IS watching
	( health_is_headless() { return 1; }
	  HEALTH_RC=2; HEALTH_PROBLEMS=1; HEALTH_FIRST_FAIL="store: unreadable"
	  health_notify_headless )
	t_eq "a run in a terminal notifies nothing -- it is already on screen" \
		"$(count_lines <"$_hn_log")" "0"

	: >"$_hn_log"
	# shellcheck disable=SC2329  # ditto
	( health_is_headless() { return 0; }; HEALTH_RC=0; HEALTH_PROBLEMS=0
	  health_notify_headless )
	t_eq "and a clean run is not an event" "$(count_lines <"$_hn_log")" "0"

	t_eq "health ends by doing this" \
		"$(sed -n '/^cmd_health() {$/,/^}$/p' "$T_MYTM" | count_match 'health_notify_headless')" "1"

	## how long an attach keeps talking
	t_eq "the gap doubles every four lines" \
		"$(attach_gap 0) $(attach_gap 3) $(attach_gap 4) $(attach_gap 7) $(attach_gap 8) $(attach_gap 12)" \
		"15 15 30 30 60 120"
	_hn_bg="$BACKGROUND_JOB"
	BACKGROUND_JOB=1
	t_eq "a daemon says it three times and then gets on with it" \
		"$(attach_says_more 0 && echo y || echo n)$(attach_says_more 2 && echo y || echo n)$(attach_says_more 3 && echo y || echo n)" \
		"yyn"
	BACKGROUND_JOB=0
	t_eq "a person watching is never cut off" \
		"$(attach_says_more 3 && echo y || echo n)$(attach_says_more 99 && echo y || echo n)" "yy"
	BACKGROUND_JOB="$_hn_bg"

	rm -f "$NOTIFY_CMD" "$_hn_log"
	NOTIFY_CMD="$_hn_nc"; HEADLESS_NOTIFY_HEALTH_WARNINGS="$_hn_w"
	MY_TM_NOTIFY_LOG="$_hn_sw"; export MY_TM_NOTIFY_LOG
}

## ssh locations. Adversarial: a host that is simply switched off must not read
## as "reachable" -- answering yes without asking is what made health report
## "no snapshots found" for a Mac that was off; a delete must never be run HERE
## for a store that is THERE, since `tmutil delete -d host:/path` addresses a
## local path; and a host with no my-tm must say which of the two ways out to
## take rather than failing at the ssh.
t_test_ssh_locations() {
	printf '\nAn ssh location is read on the host that stores it\n'
	_r7_save=$(cat "$T_ROOT/cache/locations.tsv")
	printf 'noinst\thost2:/Volumes/TM2\t\n' >>"$T_ROOT/cache/locations.tsv"

	## machine to machine, a location is named by the one thing both ends agree
	## on: where the store is. A handle is this Mac's private name for it.
	t_eq "a location resolves by its target as well as its handle" \
		"$(loc_line "$T_ROOT/store" | awk -F'\t' '{print $1}') $(loc_line store | awk -F'\t' '{print $1}')" \
		"store store"
	t_eq "an ssh location too -- this is what the remote is sent" \
		"$(loc_line "host1:/Volumes/TM.Ext" | awk -F'\t' '{print $1}')" "remote"
	t_eq "and an unknown name is still unknown" \
		"$(loc_line "/no/such/store" >/dev/null 2>&1 && echo found || echo no)" "no"

	## the ssh stub refuses to connect, which is what a Mac that is off looks like
	t_eq "a host that cannot be reached is not reachable" \
		"$(loc_reachable remote && echo reached || echo no)" "no"

	## a delete belongs where the store is
	_r7_rm=$( ( refuse_remote_delete remote rm ) 2>&1 >/dev/null )
	t_match "rm on another host's store is refused" "$_r7_rm" "ssh host1 my-tm rm"
	t_eq "and a local store is not refused at all" \
		"$( ( refuse_remote_delete store rm ) >/dev/null 2>&1; printf 'rc=%s' "$?")" "rc=1"
	t_eq "rm asks before it plans anything" \
		"$(sed -n '/^cmd_rm() {$/,/^}$/p' "$T_MYTM" | count_match 'refuse_remote_delete')" "1"
	t_eq "and thin does too" \
		"$(sed -n '/^cmd_thin() {$/,/^}$/p' "$T_MYTM" | count_match 'refuse_remote_delete')" "1"

	## a host with no my-tm on it: one way out, and nothing is copied over
	: >"$(t_calls)"
	_r7_e=$( ( remote_run noinst ls /x ) 2>&1 >/dev/null )
	t_match "a host without my-tm says how to install it" "$_r7_e" "not installed on host2 -- run: .* --install host2"
	t_eq "and neither copies my-tm over nor runs anything there" \
		"$(count_match 'scp' <"$(t_calls)") $(count_match 'ssh' <"$(t_calls)")" "0 0"

	## the retired name
	# shellcheck disable=SC2034  # config_refuse_old_names reads it through eval
	t_eq "a config still setting INDEX_REMOTE_COPY is refused, naming what replaced it" \
		"$( ( unset THIN_POLICY_TO_KEEP THIN_POLICY_PER_LOCATION POST_BACKUP \
		            POST_BACKUP_PER_LOCATION HEALTH_MAX_AGE_H AUTODETECT_LOCAL_TM_BACKUPS \
		            JOBS_ACCESS_NETWORK_VOLUMES
		      INDEX_REMOTE_COPY=1; config_refuse_old_names ) 2>&1 |
		    count_match 'use SHADOW_SSH_INDEX_FILES instead')" "1"

	## there is no way to use a host my-tm is not installed on
	t_eq "no --copy-self option exists any more" \
		"$(usage | count_match 'copy-self') $(grep -c '^[[:space:]]*--copy-self)' "$T_MYTM")" "0 0"

	## --uninstall takes a host, like --install
	## a remote error streams through as if it were local: say whose it is
	t_eq "a failed remote install names the host whose my-tm spoke" \
		"$(sed -n '/^install_remote() {$/,/^}$/p' "$T_MYTM" | count_match "my-tm, about")" "1"
	t_eq "--uninstall <HOST> does that host" \
		"$(sed -n '/^cmd_uninstall() {$/,/^}$/p' "$T_MYTM" | count_match 'uninstall_remote')" "1"

	printf '%s\n' "$_r7_save" | cache_write_locations
}

## Which locations health covers, and the checks the README promises.
## Adversarial: LOCAL must NOT mean ALL -- it was a synonym, so every daemon
## run on this Mac reached across the network to another host's store; and the
## filesystem snapshot check has to fire in BOTH directions, since none at all and
## far too many are different failures with the same cause.
t_test_health_scope() {
	printf '\nWhat a health run covers\n'
	_h8_l="${HEALTH_LOCATIONS:-}"; _h8_m="${FS_SNAP_MAX:-48}"

	_h8=$( ( HEALTH_LOCATIONS=LOCAL; health_locations ) )
	t_eq "LOCAL covers this Mac's own stores and leaves another host's alone" \
		"store:$(printf '%s\n' "$_h8" | awk '$1 == "store"' | count_lines) remote:$(printf '%s\n' "$_h8" | awk '$1 == "remote"' | count_lines)" \
		"store:1 remote:0"
	t_eq "ALL is the one that adds it" \
		"$( ( HEALTH_LOCATIONS=ALL; health_locations ) | awk '$1 == "remote"' | count_lines)" "1"
	t_eq "ON-THIS-DISK is the boot volume alone" \
		"$( ( HEALTH_LOCATIONS=ON-THIS-DISK; health_locations ) | tr '\n' ' ')" "local "
	t_eq "and a list is taken as given" \
		"$( ( HEALTH_LOCATIONS="store remote"; health_locations ) | tr '\n' ' ')" "store remote "
	t_eq "an empty setting means LOCAL, not ALL" \
		"$( ( HEALTH_LOCATIONS=""; health_locations ) | awk '$1 == "remote"' | count_lines)" "0"

	## local snapshots: too few and too many are both worth saying
	t_eq "a pile of local snapshots on the boot volume is a warning" \
		"$( ( FS_SNAP_MAX=0; cmd_health local ) 2>&1 | count_match 'local APFS snapshots on /')" "1"
	t_eq "and a normal number is not" \
		"$( ( FS_SNAP_MAX=48; cmd_health local ) 2>&1 | count_match 'local APFS snapshots on /')" "0"

	HEALTH_LOCATIONS="$_h8_l"; FS_SNAP_MAX="$_h8_m"
}

## Every default my-tm carries must be in the config --create-config emits.
## Adversarial: a setting added to the defaults and forgotten in the template
## is invisible -- --create-config writes a config that silently lacks it, and
## the value stays whatever the script says, which is the one place the config
## convention says it must not live.
t_test_every_default_is_offered() {
	printf '\nEvery default is in the config --create-config writes\n'
	## both sides pack more than one setting on a line (EJECT_RETRIES=10;
	## EJECT_WAIT=5), so every assignment on a line counts, not just the first
	# shellcheck disable=SC2016  # an awk program: $0 and p are awk's, not the shell's
	_ed_names='{ n = split($0, p, ";")
	             for (i = 1; i <= n; i++)
	                 if (match(p[i], /^[ \t]*[A-Z][A-Z0-9_]*=/)) {
	                     v = substr(p[i], RSTART, RLENGTH - 1); gsub(/[ \t]/, "", v)
	                     print v } }'
	_ed_d=$(awk -v names="x" '/^## DEFAULTS -- all neutral/ {d = 1; next}
	             /^## RUNTIME STATE \(never in the config\)/ {d = 0}
	             d' "$T_MYTM" | awk "$_ed_names" | sort -u)
	t_ne "the defaults block was found at all" "$_ed_d" ""
	_ed_c=$(cmd_create_config | awk "$_ed_names" | sort -u)
	## Deliberately not settings, each for a reason that is in the source next
	## to it: mechanism, not policy -- a leak reaper, a mount bound, and a cache
	## generation that only a code change may bump.
	_ed_skip=" TRANSIENT_TTL LOOKUP_CHUNK VS_GENERATION "
	_ed_miss=""
	for _ed_v in $_ed_d; do
		case "$_ed_skip" in *" $_ed_v "*) continue ;; esac
		printf '%s\n' "$_ed_c" | awk -v v="$_ed_v" '$0 == v {f = 1} END {exit(f ? 0 : 1)}' ||
			_ed_miss="$_ed_miss $_ed_v"
	done
	t_eq "no default is missing from the template" "${_ed_miss:-none}" "none"
}

## Registering and installing a location that lives on ANOTHER host.
## Adversarial, and both seen for real on 2026-09-16: a probe must not test a
## path of the form `ada:/Volumes/...` against THIS machine's filesystem, where
## it can never exist -- that reported "it does not look like a sparsebundle"
## about a bundle nothing had looked at; and a remote --install that FAILED
## must not record itself as installed, because every later command reads that
## record as "my-tm is set up there".
t_test_remote_add_and_install() {
	printf '\nAdding and installing on another host\n'
	_ra_save=$(cat "$T_ROOT/cache/locations.tsv")

	## the ssh stub refuses to connect, so the host is simply unreachable: the
	## honest answer is "unchecked", never a verdict on the bundle
	_ra_o=$( ( cmd_add "ada:/Volumes/backup/timeMachine/horse.sparsebundle" horse@ada ) 2>&1 )
	t_eq "an unreachable host is registered unchecked, with no verdict invented" \
		"$(printf '%s\n' "$_ra_o" | count_match 'not reachable right now') $(printf '%s\n' "$_ra_o" | count_match 'does not look like a sparsebundle')" \
		"1 0"
	t_eq "and it IS registered" \
		"$(locations_registered | awk -F'\t' '$1 == "horse@ada"' | count_lines)" "1"
	t_eq "the local path is still probed the local way" \
		"$( ( cmd_add "$T_ROOT/store" probed ) 2>&1 | count_match 'volumes:')" "1"

	## A remote install that failed leaves no claim that it succeeded. The COPY
	## has to work and the remote --install fail -- that is the real case, and a
	## failing scp returns long before the recording is even reached, so a test
	## built on one proves nothing at all.
	printf '%s\n' "$_ra_save" | cache_write_locations
	printf 'inst\tada:/Volumes/backup/tm\t\n' >>"$T_ROOT/cache/locations.tsv"
	# shellcheck disable=SC2329  # deliberate overrides: the copy works, the install does not
	_ra_rc=$( ( scp() { return 0; }; ssh() { return 1; }
	            install_remote ada 1 ) >/dev/null 2>&1; printf '%s' "$?" )
	t_eq "a failed remote --install records nothing, and says so" \
		"[$(loc_install_dir inst)] rc=$_ra_rc" "[] rc=1"
	## the directory is named here, not taken from whatever this machine's
	## config happens to say -- a test that reads the host is a test of the host
	# shellcheck disable=SC2329,SC2030  # both work; the subshell scoping is the point
	( REMOTE_INSTALL_DIR_DEFAULT="/srv/only-root"
	  scp() { return 0; }; ssh() { return 0; }; install_remote ada 1 ) >/dev/null 2>&1
	t_eq "and one that worked does record where it put my-tm" \
		"[$(loc_install_dir inst)]" "[/srv/only-root]"

	printf '%s\n' "$_ra_save" | cache_write_locations
}

## Mounts nothing recorded. Seen on horse on 2026-09-16: an index run died,
## mounts.cache was empty, and one snapshot stayed mounted -- pinned against
## Time Machine's thinning with nothing left to say it was there. The sweep
## reconciled records against reality but never the other way round, so it
## returned immediately on an empty record file and the mount leaked for ever.
## Adversarial: the scan must not reach outside MOUNT_ROOT, must not claim a
## mount that IS recorded, and must not touch a non-snapshot mount.
t_test_unrecorded_mounts() {
	printf '\nA mount nothing recorded is still my-tm mount\n'
	_um_save="$MOUNT_TABLE_FILE"; _um_mr="$MOUNT_ROOT"
	MOUNT_ROOT="$T_ROOT/mount"
	MOUNT_TABLE_FILE="$T_ROOT/um.table"
	{
		## the leak: a snapshot under MOUNT_ROOT that no record claims
		printf 'com.apple.TimeMachine.2026-09-16-040349.backup@/dev/disk5s2 on %s/.mnt/horse/2026-09-16-040349 (apfs, local, read-only, journaled)\n' "$MOUNT_ROOT"
		## the same shape, but RECORDED -- the sweep owns it by its record
		printf 'com.apple.TimeMachine.2026-09-15-010101.backup@/dev/disk5s2 on %s/.mnt/horse/2026-09-15-010101 (apfs, local, read-only, journaled)\n' "$MOUNT_ROOT"
		## a snapshot mount OUTSIDE my-tm's tree: macOS's own, none of our business
		printf 'com.apple.TimeMachine.2026-09-16-010440.local@/dev/disk3s5 on /Volumes/com.apple.TimeMachine.localsnapshots/Backups.backupdb/horse/x (apfs, local, read-only)\n'
		## and an ordinary volume under MOUNT_ROOT, which is not a snapshot
		printf '/dev/disk9s1 on %s/.mnt/plain (apfs, local, journaled)\n' "$MOUNT_ROOT"
	} >"$MOUNT_TABLE_FILE"
	printf 'aaaaaa\thorse\t%s/.mnt/horse/2026-09-15-010101\t1\t900\t1\t\n' "$MOUNT_ROOT" \
		>"$(cache_write_dir)/mounts.cache"

	_um=$(mounts_orphans)
	t_eq "the unrecorded snapshot is found" \
		"$(printf '%s\n' "$_um" | count_match '2026-09-16-040349')" "1"
	t_eq "the recorded one is left to its record" \
		"$(printf '%s\n' "$_um" | count_match '2026-09-15-010101')" "0"
	t_eq "a snapshot outside MOUNT_ROOT is none of my-tm's business" \
		"$(printf '%s\n' "$_um" | count_match 'localsnapshots')" "0"
	t_eq "and an ordinary volume under it is not a snapshot mount" \
		"$(printf '%s\n' "$_um" | count_match 'plain')" "0"
	t_eq "so exactly one is claimed" "$(printf '%s\n' "$_um" | count_lines)" "1"

	## /private/var/... and /var/... are the same place, and mount says the first
	MOUNT_ROOT="/var/lib/mine/my-tm/mount"
	printf 'com.apple.TimeMachine.2026-09-16-040349.backup@/dev/disk5s2 on /private/var/lib/mine/my-tm/mount/.mnt/horse/2026-09-16-040349 (apfs, local, read-only)\n' \
		>"$MOUNT_TABLE_FILE"
	: >"$(cache_write_dir)/mounts.cache"
	t_eq "a /private-prefixed mountpoint still counts as inside MOUNT_ROOT" \
		"$(mounts_orphans | count_lines)" "1"

	## and the sweep no longer gives up before it looks
	t_eq "the sweep looks for them before it reads its records" \
		"$(sed -n '/^sweep() {$/,/^}$/p' "$T_MYTM" | awk '/mounts_orphans/ {o = NR} /_records=\$\(mounts_read_all\)/ {r = NR}
			END {print (o && r && o < r) ? "first" : "after"}')" "first"

	: >"$(cache_write_dir)/mounts.cache"
	rm -f "$MOUNT_TABLE_FILE"
	MOUNT_TABLE_FILE="$_um_save"; MOUNT_ROOT="$_um_mr"
}

## /var and /private/var are the same place, and mount(8) prints the second
## while my-tm's own paths are the first. Adversarial, and this one cost a
## leaked mount on horse on 2026-09-16: a mountpoint lookup that misses the
## spelling answers "not mounted" about a mount that is plainly there -- and
## snap_umount believes it, drops the record for a snapshot it never released,
## and returns SUCCESS. The mount is then invisible and pinned for ever.
t_test_private_var_is_var() {
	printf '\nA mountpoint is the same place under either spelling\n'
	_pv_save="$MOUNT_TABLE_FILE"
	MOUNT_TABLE_FILE="$T_ROOT/pv.table"
	_pv_mp="/var/lib/mine/my-tm/mount/.mnt/horse/2026-09-16-040349"
	printf 'com.apple.TimeMachine.2026-09-16-040349.backup@/dev/disk5s2 on /private%s (apfs, local, nodev, nosuid, read-only, journaled)\n' \
		"$_pv_mp" >"$MOUNT_TABLE_FILE"

	t_eq "mount(8) says /private/var, my-tm asks about /var -- and is answered yes" \
		"$(mount_table_has "$_pv_mp" && echo mounted || echo no)" "mounted"
	t_eq "and asking with the /private spelling works too" \
		"$(mount_table_has "/private$_pv_mp" && echo mounted || echo no)" "mounted"
	t_eq "it is recognised as a snapshot mount either way" \
		"$(mount_table_is_snapshot "$_pv_mp" && echo snap || echo no) $(mount_table_is_snapshot "/private$_pv_mp" && echo snap || echo no)" \
		"snap snap"
	t_eq "a mountpoint that really is absent still reads as absent" \
		"$(mount_table_has /var/lib/mine/my-tm/mount/.mnt/horse/1999-01-01-000000 && echo mounted || echo no)" "no"
	## the whole point: snap_umount must NOT drop the record for a live mount
	t_eq "so a live mount is never mistaken for one already gone" \
		"$(sed -n '/^snap_umount() {$/,/^}$/p' "$T_MYTM" | count_match 'mount_table_has')" "1"

	rm -f "$MOUNT_TABLE_FILE"
	MOUNT_TABLE_FILE="$_pv_save"
}

## Where --install puts my-tm on a remote host. Seen on ada on 2026-09-16:
## /usr/local/sbin is drwxrwxr-x root:admin on a Mac with Homebrew, so a
## LaunchDaemon running my-tm as root would execute whatever any admin user
## put there -- refused, correctly. What was wrong was the WAY OUT: the message
## offered the very path it was refusing, and the directory was a literal in
## the code, so there was no way to choose another one.
t_test_remote_install_dir() {
	printf '\nWhere my-tm goes on a remote host\n'
	# shellcheck disable=SC2031  # earlier subshells set it deliberately; this reads the real one
	_ri_d="${REMOTE_INSTALL_DIR_DEFAULT:-}"
	_ri_save=$(cat "$T_ROOT/cache/locations.tsv")

	t_eq "the default is a setting, not a literal in install_remote" \
		"$(sed -n '/^install_remote() {$/,/^}$/p' "$T_MYTM" | count_match '"/usr/local/sbin"')" "0"
	t_match "and --create-config offers it" "$(cmd_create_config)" "REMOTE_INSTALL_DIR_DEFAULT"

	## a site can move it, and a location can override the site
	printf 'ri\tada:/Volumes/tm\t\n' >>"$T_ROOT/cache/locations.tsv"
	# shellcheck disable=SC2329  # the copy works so the plan is reached; the install need not
	t_match "the setting decides where it goes" \
		"$( ( REMOTE_INSTALL_DIR_DEFAULT="/opt/root-only/sbin"; scp() { return 0; }; ssh() { return 0; }
		      install_remote ada 0 ) 2>&1 )" "/opt/root-only/sbin/my-tm"
	printf '%s\n' "$_ri_save" | cache_write_locations
	printf 'ri\tada:/Volumes/tm\t/srv/rootbin\n' >>"$T_ROOT/cache/locations.tsv"
	_ri_o=$( ( REMOTE_INSTALL_DIR_DEFAULT="/opt/root-only/sbin"; install_remote ada 0 ) 2>&1 )
	t_match "and a directory recorded for the location wins over it" "$_ri_o" "/srv/rootbin/my-tm"
	## the precedence must be VISIBLE: a setting that looks ignored, in a file
	## with no command to edit it, is where the last hour went
	t_match "and says so, since the setting then has no effect" "$_ri_o" \
		"REMOTE_INSTALL_DIR_DEFAULT (/opt/root-only/sbin) does not apply"
	t_eq "but says nothing when the two agree" \
		"$( ( REMOTE_INSTALL_DIR_DEFAULT="/srv/rootbin"; install_remote ada 0 ) 2>&1 |
		    count_match 'does not apply')" "0"

	## the refusal must name the directory to FIX, never the path asked about
	_ri_bad="$T_ROOT/looseparent"
	mkdir -p "$_ri_bad/sbin"; chmod 0775 "$_ri_bad"
	: >"$_ri_bad/sbin/my-tm"
	t_match "the refusal names which directory is loose, and its mode" \
		"$(path_user_writable_at "$_ri_bad/sbin/my-tm")" "looseparent is drwxrwxr-x"
	t_eq "a path only root can write has no such directory to name" \
		"$(path_user_writable_at /usr/bin/true >/dev/null 2>&1 && echo found || echo none)" "none"
	chmod 0755 "$_ri_bad"; rm -rf "$_ri_bad"

	printf '%s\n' "$_ri_save" | cache_write_locations
	REMOTE_INSTALL_DIR_DEFAULT="$_ri_d"
}

## A step that needs a human, at a GUI, on that machine. Adversarial: the
## colour must NOT reach a file. --install is mostly run from a job, whose
## stdout is a log, and escape codes written there are noise every later reader
## has to strip -- so the prefix has to carry the meaning on its own.
t_test_attention_todo() {
	printf '\nA step only a human can take says so\n'
	_at_o=$(todo "grant it Full Disk Access" 2>&1)
	t_match "the line is prefixed so a log stays greppable" "$_at_o" "ATTENTION TODO: grant it"
	t_eq "and carries no escape codes when nothing will render them" \
		"$(printf '%s' "$_at_o" | LC_ALL=C tr -d '\040-\176' | wc -c | tr -d ' ')" "0"
	t_eq "the colour variables are empty when output is captured" \
		"[$C_RED][$C_OFF]" "[][]"

	## and --install uses it for the one step ssh can never take -- when my-fda
	## cannot do it. Anchored on the CALL, the fallback after `my-fda add`, so these
	## very lines cannot match themselves.
	t_eq "the Full Disk Access grant is a TODO, not a note" \
		"$(grep -c '^				todo "grant it Full Disk Access' "$T_MYTM")" "1"
	t_eq "and no longer a plain note" \
		"$(grep -c '^	note "grant it Full Disk Access' "$T_MYTM")" "0"
}

## The config --install finds, or writes. Adversarial: refusing when there is
## no config made `--install <HOST>` impossible to bootstrap -- the one command
## whose job is to set a machine up demanded that the machine already be set
## up. And the defaults it writes are NEUTRAL, so a run that installs them and
## says nothing has quietly given the site the wrong job labels.
t_test_install_writes_a_config() {
	printf '\n--install writes a config when the host has none\n'
	_iw_root="$T_ROOT/iwc"; rm -rf "$_iw_root"; mkdir -p "$_iw_root/site"
	_iw_body=$(sed -n '/^cmd_install() {$/,/^}$/p' "$T_MYTM")

	t_eq "no config is no longer fatal" \
		"$(printf '%s\n' "$_iw_body" | count_match 'exit 1')" "0"
	t_eq "the defaults get written instead" \
		"$(printf '%s\n' "$_iw_body" | count_match '_default_config_content >')" "1"
	t_eq "and the run says to review them, in red" \
		"$(printf '%s\n' "$_iw_body" | count_match 'todo "review')" "1"
	t_eq "an existing config is reported, not overwritten" \
		"$(printf '%s\n' "$_iw_body" | count_match 'the defaults were not written')" "1"
	## anchored on the call with its leading tabs, so this line cannot match itself
	t_eq "and as a plain line, not a warning -- it is the routine case" \
		"$(printf '%s\n' "$_iw_body" | grep -c '^		warn "a config is already in place')" "0"
	t_eq "and the GLOBAL/host pair is explained either way" \
		"$(printf '%s\n' "$_iw_body" | count_match 'GLOBAL is read first')" "1"

	## what it writes has to BE a config: sourcing it must not fail, and it must
	## carry the settings, or the host is installed against an empty file
	_default_config_content >"$_iw_root/site/my-tm.conf"
	t_eq "the written config parses as shell" \
		"$(dash -n "$_iw_root/site/my-tm.conf" 2>&1 >/dev/null; printf 'rc=%s' "$?")" "rc=0"
	t_match "and carries the site-specific values it warns about" \
		"$(cat "$_iw_root/site/my-tm.conf")" "MAINT_JOB="

	## a warning is yellow ONLY where something renders it
	t_eq "warnings carry no escape codes when captured" \
		"$(warn "plain" 2>&1 | LC_ALL=C tr -d '\040-\176' | tr -d '\n' | wc -c | tr -d ' ')" "0"

	rm -rf "$_iw_root"
}

## Using a my-tm that is already on the host. Seen on ada on 2026-09-16: a copy
## --install put in /LINKS/local/sbin made the farm link /LINKS/sbin/my-tm point
## at it, so no later site promotion ever reached ada. Adversarial on both ends:
## a found my-tm must not be copied over OR chmod-ed, and --uninstall must never
## remove one it did not put there -- rm-ing /LINKS/sbin/my-tm would break the
## host's own farm link.
t_test_install_uses_existing_my_tm() {
	printf '\nA my-tm already on the host is used, never replaced\n'
	_ue_save=$(cat "$T_ROOT/cache/locations.tsv")
	_ue_calls="$T_ROOT/ue.calls"
	printf 'ue\tada:/Volumes/tm\t\n' >>"$T_ROOT/cache/locations.tsv"

	## found: no scp, no chmod, and the found directory is what gets recorded
	: >"$_ue_calls"
	# shellcheck disable=SC2329  # deliberate overrides for this one call
	( remote_find_my_tm() { printf '/LINKS/sbin/my-tm\n'; }
	  scp() { printf 'scp %s\n' "$*" >>"$_ue_calls"; return 0; }
	  ssh() { printf 'ssh %s\n' "$*" >>"$_ue_calls"; return 0; }
	  install_remote ada 1 ) >/dev/null 2>&1
	t_eq "a found my-tm is not copied over" "$(count_match 'scp' <"$_ue_calls")" "0"
	t_eq "nor chmod-ed -- it keeps the host's own modes" "$(count_match 'chmod' <"$_ue_calls")" "0"
	t_eq "and it is the one that runs the install" \
		"$(count_match '/LINKS/sbin/my-tm --install go' <"$_ue_calls")" "1"
	t_eq "its directory is what gets recorded" "[$(loc_install_dir ue)]" "[/LINKS/sbin]"
	## ONE line about where, and it must be the truth: the run on ada announced
	## /LINKS/local/sbin, explained why, then used /LINKS/sbin
	printf '%s\n' "$_ue_save" | cache_write_locations
	printf 'ue\tada:/Volumes/tm\t/LINKS/local/sbin\n' >>"$T_ROOT/cache/locations.tsv"
	# shellcheck disable=SC2329  # deliberate overrides for this one call
	_ue_o=$( ( remote_find_my_tm() { printf '/LINKS/sbin/my-tm\n'; }
	           install_remote ada 0 ) 2>&1 )
	t_eq "a found my-tm is announced once, and nothing else is" \
		"$(printf '%s\n' "$_ue_o" | count_match 'remote install on') $(printf '%s\n' "$_ue_o" | count_match '/LINKS/local/sbin')" \
		"1 0"
	t_eq "and a recorded directory it is not using is not explained" \
		"$(printf '%s\n' "$_ue_o" | count_match 'does not apply')" "0"

	## not found: copied into REMOTE_INSTALL_DIR_DEFAULT as before
	printf '%s\n' "$_ue_save" | cache_write_locations
	printf 'ue\tada:/Volumes/tm\t\n' >>"$T_ROOT/cache/locations.tsv"
	: >"$_ue_calls"
	# shellcheck disable=SC2329,SC2030  # deliberate overrides and scoping
	( REMOTE_INSTALL_DIR_DEFAULT="/srv/only-root"
	  remote_find_my_tm() { return 1; }
	  scp() { printf 'scp %s\n' "$*" >>"$_ue_calls"; return 0; }
	  ssh() { printf 'ssh %s\n' "$*" >>"$_ue_calls"; return 0; }
	  install_remote ada 1 ) >/dev/null 2>&1
	t_eq "with none on the host, one is copied in" \
		"$(count_match 'scp' <"$_ue_calls") $(count_match '/srv/only-root/my-tm' <"$_ue_calls")" "1 2"

	## --uninstall: remove only what --install copied
	printf '%s\n' "$_ue_save" | cache_write_locations
	printf 'ue\tada:/Volumes/tm\t/LINKS/sbin\n' >>"$T_ROOT/cache/locations.tsv"
	: >"$_ue_calls"
	# shellcheck disable=SC2329  # deliberate override
	( ssh() { printf 'ssh %s\n' "$*" >>"$_ue_calls"; return 0; }
	  uninstall_remote ada 1 ) >/dev/null 2>&1
	t_eq "--uninstall never removes a my-tm the host keeps itself" \
		"$(count_match 'rm -f' <"$_ue_calls")" "0"

	printf '%s\n' "$_ue_save" | cache_write_locations
	printf 'ue\tada:/Volumes/tm\t/srv/only-root\n' >>"$T_ROOT/cache/locations.tsv"
	: >"$_ue_calls"
	# shellcheck disable=SC2329,SC2030  # deliberate override and scoping
	( REMOTE_INSTALL_DIR_DEFAULT="/srv/only-root"
	  ssh() { printf 'ssh %s\n' "$*" >>"$_ue_calls"; return 0; }
	  uninstall_remote ada 1 ) >/dev/null 2>&1
	t_eq "but does remove one --install copied in" \
		"$(count_match 'rm -f /srv/only-root/my-tm' <"$_ue_calls")" "1"

	rm -f "$_ue_calls"
	printf '%s\n' "$_ue_save" | cache_write_locations
}

## ls columns hold their line whatever the values. Adversarial, from a real
## listing on horse: 1011.5M, 433.9k and 202.8x! were wider than the fixed
## widths, and pushed every later column out of line on the one row that
## most needed reading.
t_test_ls_columns_align() {
	printf '\nls keeps its columns aligned\n'
	_la=$(printf 'ID\tADDED\tDRIFT\tVOL\naaaaaa\t931.2M\t0.5x\tData\nbbbbbb\t1011.5M\t202.8x!\tData\ncc\t1.1G\t1.0x\tData\n' |
		table_align "lrrl")
	t_eq "every row puts VOL at the same column" \
		"$(printf '%s\n' "$_la" | awk '{print index($0, " Data") + index($0, " VOL")}' | sort -u | count_lines)" "1"
	t_eq "and right-aligned numbers end at the same column" \
		"$(printf '%s\n' "$_la" | awk 'NR > 1 {print index($0, "M ") + index($0, "G ")}' | sort -u | count_lines)" "1"
	t_eq "the listing uses it" \
		"$(sed -n '/^cmd_ls() {$/,/^}$/p' "$T_MYTM" | count_match 'table_align')" "1"
	_lb=$(cmd_ls store 2>/dev/null | grep -v '^ -->')
	t_match "and has an INDEXED column" "$_lb" "INDEXED"
}

## what the index is doing, visible where people look. Adversarial: indexer
## liveness was kill -0, which a non-root user gets "not permitted" for on
## root's process -- read as "not running", so `my-tm` run by a person never
## saw the walk in progress. PID 1 is root's and always alive: exactly that case.
t_test_index_progress_visible() {
	printf '\nIndexing in progress is visible\n'
	t_eq "a live process owned by root counts as running" \
		"$(indexer_still_running indexer 1 && echo alive || echo gone)" "alive"
	_ipv_mc="$(cache_write_dir)/mounts.cache"
	_ipv_save=$(cat "$_ipv_mc" 2>/dev/null)
	_ipv_ts=$(snap_names store | tail -n 1)
	printf 'zz11zz\tstore\t%s/.mnt/store/%s\t%s\t86400\t1\tindexer\n' "$MOUNT_ROOT" "$_ipv_ts" "$(( $(now_epoch) - 300 ))" >"$_ipv_mc"
	t_eq "the walk is found, with the snapshot it holds" \
		"$(index_in_progress store | awk '{print $1}')" "$_ipv_ts"
	t_eq "and ls marks that snapshot now" \
		"$(cmd_ls store 2>/dev/null | grep -v '^ -->' | awk -v t="$(ts_display "$_ipv_ts")" 'index($0, t) {print ($0 ~ / now /) ? "now" : "not"}')" "now"
	printf 'zz11zz\tstore\t%s/.mnt/store/%s\t1\t86400\t999999\tindexer\n' "$MOUNT_ROOT" "$_ipv_ts" >"$_ipv_mc"
	t_eq "a dead indexer is not reported as walking" \
		"$(index_in_progress store >/dev/null && echo found || echo none)" "none"
	printf '%s\n' "$_ipv_save" | grep -v '^$' >"$_ipv_mc"
}

## Index size per location, and per indexed snapshot. Adversarial: the size
## must be THIS location's files only -- a neighbour's index in the same
## directory must not be counted -- and the average must divide by what the
## index covers, not by how many snapshots the store has.
t_test_status_index_size() {
	printf '\nstatus shows what each index costs\n'
	_sz_d="$(cache_write_dir)/index"; mkdir -p "$_sz_d"
	_sz_save=$(cat "$T_ROOT/cache/locations.tsv")
	loc_set_index store 1
	## 2 snapshots covered, 1 MiB of database; a neighbour's 4 MiB alongside
	dd if=/dev/zero of="$_sz_d/store.db" bs=1024 count=1024 2>/dev/null
	snap_names store | head -n 2 >"$_sz_d/store.covered"
	dd if=/dev/zero of="$_sz_d/remote.db" bs=1024 count=4096 2>/dev/null

	_sz_b=$(index_loc_bytes store)
	t_eq "the size is this location's files, not its neighbour's" \
		"$([ "$_sz_b" -ge 1048576 ] && [ "$_sz_b" -lt 2097152 ] && echo own || echo "wrong:$_sz_b")" "own"
	_sz_row=$(cmd_status 2>/dev/null | awk '$1 == "store"')
	t_eq "the row carries INDEX and PER SNAP" \
		"$(printf '%s' "$_sz_row" | awk '{print ($(NF-1) != "-" && $NF != "-") ? "both" : "missing"}')" "both"
	t_eq "and the header names them" \
		"$(cmd_status 2>/dev/null | head -n 1 | count_match 'INDEX  PER SNAP')" "1"
	## half covered: the size gains an estimate for the whole store
	snap_names store | head -n 1 >"$_sz_d/store.covered"
	_sz_est=$(cmd_status 2>/dev/null | awk '$1 == "store"')
	t_match "while only part is indexed, INDEX estimates the whole" "$_sz_est" "/ ~"
	snap_names store | head -n 2 >"$_sz_d/store.covered"
	t_eq "and says nothing more once everything is covered" \
		"$(cmd_status 2>/dev/null | awk '$1 == "store"' | count_match '/ ~')" "0"
	t_eq "a location with no index shows -" \
		"$(cmd_status 2>/dev/null | awk '$1 == "local" {print $(NF-1) $NF}')" "--"

	rm -f "$_sz_d/store.db" "$_sz_d/store.covered" "$_sz_d/remote.db"
	printf '%s\n' "$_sz_save" | cache_write_locations
}

## Per-run caching and the private run directory. Adversarial: a cached
## location list must not HIDE a location added or forgotten during the same
## run -- add then reading it back is exactly that; a host must be asked once,
## but its "no" must be remembered too, or an unreachable host costs a timeout
## per lookup; and nothing per-run may sit at a name another user can predict.
t_test_run_cache() {
	printf '\nOne run builds the location list once and asks each host once\n'
	## the private directory
	t_eq "per-run files live in a private mktemp directory" \
		"$(printf '%s\n' "$RUN_DIR" | grep -Ec '/my-tm\.run\.[A-Za-z0-9]{6}$') $(stat -f '%Lp' "$RUN_DIR")" \
		"1 700"
	t_eq "all three transient lists are inside it" \
		"$(printf '%s\n' "$TRANSIENT_LIST" "$TRANSIENT_VOLUMES" "$TRANSIENT_IMAGES" | grep -cF "$RUN_DIR/")" "3"
	## a subshell with its own EXIT trap must not take the directory with it
	( cleanup_run_dir )
	t_eq "a subshell cannot remove the run's directory" \
		"$([ -d "$RUN_DIR" ] && echo kept || echo removed)" "kept"
	## built in two pieces so this line cannot match itself
	_rc_old='TMPDIR:-/tmp}/'"\.my-tm\."
	t_eq "no per-run name under a guessable /tmp path remains" \
		"$(grep -c "$_rc_old" "$T_MYTM")" "0"
	_rc_td="$T_ROOT/rt"; mkdir -p "$_rc_td"
	TMPDIR="$_rc_td" "$T_MYTM" --version >/dev/null 2>&1
	t_eq "and the directory is gone when the run ends" \
		"$(find "$_rc_td" -name 'my-tm.run.*' 2>/dev/null | count_lines)" "0"
	## EVERY temp of a run goes inside it, or a run that is interrupted leaves
	## it in /tmp -- which is what happened, 21 files deep, until each call
	## stopped naming /tmp itself. The word is built in two pieces so this
	## check cannot match itself; a failure names the lines.
	_rc_mk='mk''temp'
	t_eq "every temp is made by the tmp_* family" \
		"$(awk -v k="$_rc_mk" '
			$0 !~ (k " (-d )?[\"/]") { next }    # prose about it, not a call
			/^[[:space:]]*#/           { next }    # a comment about one
			/^tmp_[a-z_]+\(\)/         { next }    # the family itself
			/^RUN_DIR=/                { next }    # the run directory, made once
			index($0, ".my-tm.XXXXXX") { next }    # atomic_write: beside its target
			index($0, "\"$T_ROOT/")    { next }    # the suite own fixtures
			{ printf "line %d: %s\n", NR, $0 }
		' "$T_MYTM")" ""
	_rc_t=$(tmp_file rctest)
	t_eq "...and that is where tmp_file puts one" \
		"$(printf '%s\n' "$_rc_t" | grep -cF "$RUN_DIR/")" "1"
	rm -f "$_rc_t"

	_rc_log="$T_ROOT/rc.calls"; : >"$_rc_log"
	_rc_save=$(cat "$T_ROOT/cache/locations.tsv")
	# shellcheck disable=SC2329  # deliberate overrides, in a subshell with the cache ON
	_rc_out=$( (
		RUN_CACHE=1; RUN_DIR=$(mktemp -d "$T_ROOT/my-tm.run.XXXXXX")
		destinations_scan() { printf 'scan\n' >>"$_rc_log"; }
		locations_all >/dev/null; locations_all >/dev/null; locations_all >/dev/null
		printf 'builds=%s ' "$(count_match scan <"$_rc_log")"
		## a write during the run must be seen straight away
		printf 'added\t%s/store\t\n' "$T_ROOT" | { cat "$T_ROOT/cache/locations.tsv"; cat; } | cache_write_locations
		printf 'sees_add=%s ' "$(locations_all | awk -F'\t' '$1 == "added"' | count_lines)"
		cmd_forget added >/dev/null 2>&1
		printf 'sees_forget=%s ' "$(locations_all | awk -F'\t' '$1 == "added"' | count_lines)"
		ssh() { printf 'ssh %s\n' "$*" >>"$_rc_log"; printf '%s\n' "$*" | grep -q ' up true$'; }
		remote_reachable up; remote_reachable up; remote_reachable down; remote_reachable down
		printf 'ssh_up=%s ssh_down=%s ' "$(count_match ' up true' <"$_rc_log")" "$(count_match ' down true' <"$_rc_log")"
		remote_reachable up && printf 'up=yes ' || printf 'up=no '
		remote_reachable down && printf 'down=yes' || printf 'down=no'
	) 2>/dev/null )
	t_eq "the list is built once however often it is asked for" "${_rc_out%% *}" "builds=1"
	t_match "a location added during the run is seen at once" "$_rc_out" "sees_add=1"
	t_match "and one forgotten is gone at once" "$_rc_out" "sees_forget=0"
	t_match "each host is asked once, whatever the answer" "$_rc_out" "ssh_up=1 ssh_down=1"
	t_match "and the remembered answers are the real ones" "$_rc_out" "up=yes down=no"
	printf '%s\n' "$_rc_save" | cache_write_locations
}

## REGRESSION: open wrote the file it fetches to "$TMPDIR/<the file's name>",
## a name anyone can predict -- and with TMPDIR unset (a root cron job, a
## LaunchDaemon) that is /tmp/<name>, where any local user can plant a symlink
## and have the root run write through it, wherever it points.
## Adversarial: that predictable name IS planted here, as a symlink to a file
## that must still be empty afterwards. This is also the one temp that may NOT
## live in RUN_DIR -- an application opens it after my-tm has exited -- so the
## test holds both halves: unpredictable, and kept.
t_test_open_keeps_what_it_hands_over() {
	printf '\nopen keeps the file it hands to an application\n'
	_op_k=$(tmp_kept_dir opencheck)
	t_eq "a kept directory sits BESIDE the run's own, never inside it" \
		"$(dirname "$_op_k")" "$RUN_TMPDIR"
	rmdir "$_op_k"
	_op_t="$T_ROOT/op"; mkdir "$_op_t"
	_op_bait="$T_ROOT/op.bait"; : >"$_op_bait"
	ln -s "$_op_bait" "$_op_t/report.pdf"
	_op_calls="$T_ROOT/op.calls"; : >"$_op_calls"
	## the seam: no ssh, no application, just the branch under test
	# shellcheck disable=SC2329  # deliberate overrides, inside a subshell
	_op_out=$( (
		RUN_TMPDIR="$_op_t"; TMPDIR="$_op_t"
		snapshot_file() {
			printf 'remote\t2026-08-23-005931\tABC123\t/mnt/x/report.pdf\treport.pdf\n'
		}
		cmd_cat() { printf 'the fetched bytes\n'; }
		open() { printf '%s\n' "$1" >>"$_op_calls"; }
		cmd_open ABC123 report.pdf
	) 2>&1 )
	_op_path=$(cat "$_op_calls")
	t_eq "the planted name is not written through" \
		"$(wc -c <"$_op_bait" | tr -d ' ')" "0"
	t_eq "the file goes in a directory of its own, named by mktemp" \
		"$(printf '%s\n' "$_op_path" | grep -cE "^$_op_t/my-tm\.open\.[A-Za-z0-9]{6}/report\.pdf\$")" "1"
	t_eq "...which only its owner can read" \
		"$(stat -f '%Lp' "$(dirname "$_op_path")" 2>/dev/null)" "700"
	t_eq "the file keeps its own name, so the application knows it" \
		"$(basename "$_op_path")" "report.pdf"
	t_eq "and holds what was fetched" "$(cat "$_op_path")" "the fetched bytes"
	t_match "and the run says it stays" "$_op_out" "stays there"
	rm -rf "$_op_t" "$_op_bait" "$_op_calls"
}

## REGRESSION: a run made its temps in /tmp, so a run that did NOT reach its
## own cleanup left them there -- 12 my-tm.att.*, 9 my-tm.rm.* and a 4.4 MB
## .err on horse, from one night of interrupted attach loops.
## Adversarial on three counts: the private directory must EXIST while the run
## lives (or "nothing left behind" is equally true of a run that never
## started), the signal is a REAL SIGINT and not a call to the handler, and it
## reaches the whole process GROUP -- my-tm blocks deep inside nested $(...)
## subshells, and a signal to the top shell alone reaches none of them.
t_test_interrupted_run_leaves_nothing() {
	printf '\nAn interrupted run leaves no temp file behind\n'
	_ir_d="$T_ROOT/int"; mkdir "$_ir_d" "$_ir_d/tmp" "$_ir_d/stub"
	## --version is the vehicle: no config, no cache, no store, and shasum is
	## the first thing it runs -- so the run is certainly alive, and its
	## directory certainly made, when the signal arrives. The stub waits on a
	## marker rather than for ever: the cleanup the trap runs calls commands
	## too, and a stub that never answers would hang that instead.
	_ir_mark="$_ir_d/block"; : >"$_ir_mark"
	## The stub also REPORTS that it was reached. Waiting for the run directory
	## is not enough: that is made right after the traps are armed, but on a
	## loaded machine the signal could still land in the startup sourcing, and
	## then the test measured the window instead of the handler. shasum runs in
	## the command itself, so "reached" means the run is past all of that.
	printf '#!/bin/sh\n: >"%s"\nwhile [ -e "%s" ]; do sleep 0.1; done\nexit 0\n' \
		"$_ir_d/reached" "$_ir_mark" >"$_ir_d/stub/shasum"
	chmod 0755 "$_ir_d/stub/shasum"
	## perl does two things dash cannot here: `set -m` needs a tty, so this is
	## the only way to give the run a process group of its own to signal; and a
	## non-interactive shell starts a BACKGROUND job with SIGINT IGNORED, which
	## no later trap can take back -- so the default disposition goes back on.
	# shellcheck disable=SC2016  # single quotes on purpose: perl's own $SIG
	TMPDIR="$_ir_d/tmp" PATH="$_ir_d/stub:$PATH" \
		perl -e '$SIG{INT} = "DEFAULT"; setpgrp(0, 0); exec @ARGV' \
		"$T_MYTM" --version >/dev/null 2>&1 &
	_ir_pid=$!
	_ir_i=0; _ir_saw=0
	while [ "$_ir_i" -lt 100 ]; do
		[ -e "$_ir_d/reached" ] && { _ir_saw=1; break; }
		_ir_i=$(( _ir_i + 1 )); sleep 0.1
	done
	t_eq "the run reaches its command, so the traps are armed" "$_ir_saw" "1"
	t_eq "the run's private directory is there while it runs" \
		"$( [ -n "$(find "$_ir_d/tmp" -name 'my-tm.run.*' 2>/dev/null)" ] && echo 1 || echo 0 )" "1"
	kill -INT -"$_ir_pid" 2>/dev/null
	rm -f "$_ir_mark"
	wait "$_ir_pid"; _ir_rc=$?
	t_eq "an interrupted run ends 130, as an interrupt does" "$_ir_rc" "130"
	t_eq "and leaves nothing of itself behind" \
		"$(find "$_ir_d/tmp" -mindepth 1 2>/dev/null | count_lines)" "0"
	rm -rf "$_ir_d"

	## ...and the ORDER that makes the above possible at every instant, not only
	## once the run is going: the handler is armed BEFORE the directory exists.
	## It used to be the other way round -- the directory at the top of the file,
	## the traps ~2900 lines of sourcing later -- so a signal in between killed
	## the shell with the directory already on disk and nothing to remove it.
	## That is not reachable from a test (the window is the sourcing itself), and
	## the exit code cannot see it either: a shell KILLED by SIGINT reports 130
	## just as the handler does. Horse's loaded auto run hit it on 2026-11-12.
	_ir_trap=$(awk '/^trap .cleanup_all; exit 130. INT$/ { print NR; exit }' "$T_MYTM")
	_ir_made=$(awk '/^RUN_DIR=/ { print NR; exit }' "$T_MYTM")
	t_eq "the interrupt handler is armed before the run directory is made" \
		"$( [ -n "$_ir_trap" ] && [ -n "$_ir_made" ] && [ "$_ir_trap" -lt "$_ir_made" ] \
			&& echo yes || echo "no (trap ${_ir_trap:-none}, dir ${_ir_made:-none})" )" "yes"
}

## Naming a location by its path. Adversarial, from horse@ada: ada's my-tm was
## sent a path it had never registered and answered "no such location", so the
## row stayed empty for ever. But accepting a path must not turn EVERY path into
## a location: only one holding a store, never through the bare-word ladder
## (where a path is a file to look up), never persisted, and never for a
## command that writes the list or deletes snapshots. And a registered store
## named by its path must resolve to its HANDLE, not be used as one.
t_test_loc_resolve() {
	printf '\nA location named by its path\n'
	_lr_save=$(cat "$T_ROOT/cache/locations.tsv")
	_lr_s="$T_ROOT/unregistered"; mkdir -p "$_lr_s" "$T_ROOT/plaindir"
	cp "$T_ROOT/store/backup_manifest.plist" "$_lr_s/"

	t_eq "a registered store named by its path resolves to its handle" \
		"$(loc_resolve "$T_ROOT/store") $(loc_resolve store)" "store store"
	_lr_o=$( (
		RUN_DIR=$(mktemp -d "$T_ROOT/my-tm.run.XXXXXX")
		printf 'plain=%s ' "$(loc_resolve "$_lr_s" >/dev/null 2>&1 && echo found || echo refused)"
		_h=$(loc_resolve "$_lr_s" adhoc) || _h=none
		printf 'adhoc=%s ' "$_h"
		printf 'target=%s ' "$( [ "$(loc_target "$_h")" = "$_lr_s" ] && echo ok || echo wrong)"
		printf 'again=%s ' "$(loc_resolve "$_lr_s" adhoc)"
		printf 'nostore=%s ' "$(loc_resolve "$T_ROOT/plaindir" adhoc >/dev/null 2>&1 && echo found || echo refused)"
		printf 'relative=%s ' "$(cd "$T_ROOT" && loc_resolve unregistered adhoc >/dev/null 2>&1 && echo found || echo refused)"
		printf 'ladder=%s ' "$(classify_one "$_lr_s" 2>/dev/null | cut -f1)"
		printf 'noindex=%s' "$( ( cmd_no_index "$_lr_s" ) >/dev/null 2>&1 && echo accepted || echo refused)"
	) 2>/dev/null )
	t_match "an unregistered path is not a location to a command that writes" "$_lr_o" "plain=refused"
	t_match "a read command takes it, under a handle of its own" "$_lr_o" "adhoc=path-unregistered"
	t_match "which leads back to the path" "$_lr_o" "target=ok"
	t_match "and naming it again gives the same handle, not a second one" "$_lr_o" "again=path-unregistered "
	t_match "a directory with no store in it is not a location" "$_lr_o" "nostore=refused"
	t_match "nor is a relative path" "$_lr_o" "relative=refused"
	t_eq "a bare path to look up stays a path" \
		"$(printf '%s' "$_lr_o" | sed -n 's/.*ladder=\([a-z]*\).*/\1/p')" "path"
	t_match "no-index refuses a store nothing registered" "$_lr_o" "noindex=refused"
	t_eq "and nothing was written to locations.tsv" \
		"$(cat "$T_ROOT/cache/locations.tsv")" "$_lr_save"
	## the table by path is the table by handle
	t_eq "ls by path shows the same table as ls by handle" \
		"$(cmd_ls "$T_ROOT/store" 2>&1 | shasum)" "$(cmd_ls store 2>&1 | shasum)"

	rm -rf "$_lr_s" "$T_ROOT/plaindir"
	printf '%s\n' "$_lr_save" | cache_write_locations
}

## A volume's device, from the mount table. Adversarial: diskutil info blocked
## for 11 s on a busy disk and made status take 12 s, so the answer must come
## without it; but a mounted SNAPSHOT of the same disk must not be taken for the
## volume, and /Volumes/TM must not match /Volumes/TM2.
t_test_vol_device() {
	printf '\nA volume device comes from the mount table\n'
	_vd_save="$MOUNT_TABLE_FILE"
	MOUNT_TABLE_FILE="$T_ROOT/vd.table"
	{
		printf 'com.apple.TimeMachine.2026-09-16-234954.backup@/dev/disk5s2 on /Volumes/TM (apfs, local, read-only)\n'
		printf '/dev/disk7s1 on /Volumes/TM2 (apfs, local, journaled)\n'
		printf '/dev/disk5s2 on /Volumes/TM (apfs, local, nodev, nosuid, journaled)\n'
	} >"$MOUNT_TABLE_FILE"
	: >"$(t_calls)"
	t_eq "the device is read from the table" "$(vol_device /Volumes/TM)" "disk5s2"
	t_eq "without asking diskutil" "$(count_match 'diskutil info' <"$(t_calls)")" "0"
	## the longer name FIRST, so a prefix match would take it for /Volumes/TM
	{
		printf '/dev/disk7s1 on /Volumes/TM2 (apfs, local, journaled)\n'
		printf '/dev/disk5s2 on /Volumes/TM (apfs, local, journaled)\n'
	} >"$MOUNT_TABLE_FILE"
	t_eq "a volume whose name only starts the same is a different volume" \
		"$(vol_device /Volumes/TM)" "disk5s2"
	rm -f "$MOUNT_TABLE_FILE"
	MOUNT_TABLE_FILE="$_vd_save"
}

## The name index grew by a FULL path list per snapshot (~57 MB each) although
## find only asks the union. An increment now holds what its snapshot adds.
## Adversarial: the snapshot walked second is OLDER and becomes the baseline --
## a path only it holds is in no delta as a real row, so a delta-only
## increment would lose it from find.
t_test_index_increment_only_new() {
	printf '\nA name-index increment holds only the paths its snapshot adds\n'
	## the suite stubs locate.mklocatedb on PATH; this test needs the real one
	if [ ! -x /usr/libexec/locate.mklocatedb ]; then
		t_skip "increments through the real locate tools" "/usr/libexec/locate.mklocatedb not present"
		return 0
	fi
	_tinc_ix=$(index_dir); rm -f "$_tinc_ix"/store.*db; rm -rf "$(vs_dir store)"
	_tinc_fs="$T_ROOT/incfs"
	_tinc_old=2026-02-01-000000; _tinc_new=2026-03-01-000000
	mkdir -p "$_tinc_fs/$_tinc_old/a" "$_tinc_fs/$_tinc_new/a"
	: >"$_tinc_fs/$_tinc_old/a/common.txt"; : >"$_tinc_fs/$_tinc_old/a/only-old.txt"
	: >"$_tinc_fs/$_tinc_new/a/common.txt"; : >"$_tinc_fs/$_tinc_new/a/only-new.txt"
	(
		# shellcheck disable=SC2329  # called by index_one
		snap_mount() { return 0; }
		# shellcheck disable=SC2329
		snap_umount() { return 0; }
		# shellcheck disable=SC2329
		mnt_volume_path() { printf '%s/%s\n' "$_tinc_fs" "$2"; }
		# shellcheck disable=SC2329
		locate_tool() { printf '/usr/libexec/%s\n' "$1"; }
		index_one store "$_tinc_new" >/dev/null 2>&1
		index_one store "$_tinc_old" >/dev/null 2>&1
	)
	_tinc_i0=$(locate -d "$_tinc_ix/store.inc.00.db" '*' 2>/dev/null | count_lines)
	_tinc_i1=$(locate -d "$_tinc_ix/store.inc.01.db" '*' 2>/dev/null | tr '\n' ' ')
	t_eq "the first walk holds the whole snapshot" "$_tinc_i0" "3"
	t_eq "an older walk that becomes the baseline holds its whole list too" \
		"$_tinc_i1" "/a /a/common.txt /a/only-old.txt "
	## index_dbs puts the system database first; only this store's paths matter
	_tinc_found=$(locate -d "$(index_dbs store)" '*only-*' 2>/dev/null | grep '^/a/' | LC_ALL=C sort -u | tr '\n' ' ')
	t_eq "the union still finds a path only either snapshot held" \
		"$_tinc_found" "/a/only-new.txt /a/only-old.txt "

	## a later walk after both: only its own additions
	_tinc_later=2026-04-01-000000
	## unchanged files keep their mtime, as they do in a real snapshot
	cp -Rp "$_tinc_fs/$_tinc_new" "$_tinc_fs/$_tinc_later"
	: >"$_tinc_fs/$_tinc_later/a/brand-new.txt"
	(
		# shellcheck disable=SC2329
		snap_mount() { return 0; }
		# shellcheck disable=SC2329
		snap_umount() { return 0; }
		# shellcheck disable=SC2329
		mnt_volume_path() { printf '%s/%s\n' "$_tinc_fs" "$2"; }
		# shellcheck disable=SC2329
		locate_tool() { printf '/usr/libexec/%s\n' "$1"; }
		index_one store "$_tinc_later" >/dev/null 2>&1
	)
	## (its directory changed too: one more entry)
	t_eq "a newer walk's increment holds only what it adds" \
		"$(locate -d "$_tinc_ix/store.inc.02.db" '*' 2>/dev/null | tr '\n' ' ')" "/a /a/brand-new.txt "
	rm -f "$_tinc_ix"/store.*db "$(index_covered_file store)"; rm -rf "$(vs_dir store)" "$_tinc_fs"
}

## A walk cut short must leave its snapshot UNINDEXED. Adversarial: the walk
## pipeline ends in sort, and sort succeeds just as well on the half a list a
## disk pulled mid-walk leaves -- so the tempting shape, mark it covered and
## move on, closes the snapshot for good and find answers from half of it,
## confidently, for ever. The two cases that matter both look like success
## from inside the pipeline: find itself failing, and the location going away.
## The third is what keeps the guard from being worse than the bug: a healthy
## walk must still be covered, or nothing is ever indexed again.
t_test_a_cut_short_walk_stays_unindexed() {
	printf '\nA walk cut short leaves its snapshot to the next run\n'
	_cw_ix=$(index_dir); rm -f "$_cw_ix"/store.*db "$(index_covered_file store)"
	rm -rf "$(vs_dir store)"
	_cw_fs="$T_ROOT/cutfs"
	_cw_ts=2026-05-01-000000
	mkdir -p -- "$_cw_fs/$_cw_ts/a"
	: >"$_cw_fs/$_cw_ts/a/one.txt"; : >"$_cw_fs/$_cw_ts/a/two.txt"

	## 1. find failed half-way, the disk is still there: a partial list
	_cw_out=$( (
		# shellcheck disable=SC2329  # called by index_one
		snap_mount() { return 0; }
		# shellcheck disable=SC2329
		snap_umount() { return 0; }
		# shellcheck disable=SC2329
		mnt_volume_path() { printf '%s/%s\n' "$_cw_fs" "$2"; }
		# shellcheck disable=SC2329
		find() { command find "$@"; return 1; }
		index_one store "$_cw_ts"; printf 'rc=%s\n' "$?"
	) 2>&1 )
	t_eq "a walk whose find failed is reported as unfinished" \
		"$(printf '%s\n' "$_cw_out" | count_match 'the walk did not finish')" "1"
	t_eq "...naming find's own status, which the pipeline threw away" \
		"$(printf '%s\n' "$_cw_out" | count_match 'find exited 1')" "1"
	t_eq "...and index_one fails instead of reporting success" \
		"$(printf '%s\n' "$_cw_out" | count_match 'rc=1')" "1"
	t_eq "...and the snapshot is NOT written off as covered" \
		"$(index_covered_count store)" "0"

	## 2. the location went away under the walk: say which, do not guess
	_cw_gone=$( (
		# shellcheck disable=SC2329
		snap_mount() { return 0; }
		# shellcheck disable=SC2329
		snap_umount() { return 0; }
		# shellcheck disable=SC2329
		mnt_volume_path() { printf '%s/%s\n' "$_cw_fs" "$2"; }
		# shellcheck disable=SC2329
		loc_reachable() { return 1; }
		index_one store "$_cw_ts"; printf 'rc=%s\n' "$?"
	) 2>&1 )
	t_eq "a location that went away is named as the reason" \
		"$(printf '%s\n' "$_cw_gone" | count_match 'is no longer reachable')" "1"
	t_eq "...and that snapshot stays uncovered too" "$(index_covered_count store)" "0"
	t_eq "...and it answers 3, not 1: the disk is gone, not this snapshot" \
		"$(printf '%s\n' "$_cw_gone" | count_match 'rc=3')" "1"

	## 3. the same snapshot walked cleanly -- this is what resuming IS
	_cw_ok=$( (
		# shellcheck disable=SC2329
		snap_mount() { return 0; }
		# shellcheck disable=SC2329
		snap_umount() { return 0; }
		# shellcheck disable=SC2329
		mnt_volume_path() { printf '%s/%s\n' "$_cw_fs" "$2"; }
		index_one store "$_cw_ts"; printf 'rc=%s\n' "$?"
	) 2>&1 )
	t_eq "the next run walks it, with nothing to say about an unfinished walk" \
		"$(printf '%s\n' "$_cw_ok" | count_match 'the walk did not finish')" "0"
	t_eq "...and succeeds" "$(printf '%s\n' "$_cw_ok" | count_match 'rc=0')" "1"
	t_eq "...and ONLY THEN is it covered" "$(index_covered_count store)" "1"

	rm -f "$_cw_ix"/store.*db "$(index_covered_file store)"
	rm -rf "$(vs_dir store)" "$_cw_fs"
}

## An overnight walk that lost 29 of its 57 targets ended on the same silence
## as one that walked all 57 (horse, 2026-10-31): the only record was 29 pairs
## of warnings, and reading them was how anyone found out. Worse, each pair was
## ONE event said twice -- snap_mount naming the snapshot as gone, index_one
## restating it as "mount failed" with a raw timestamp, so the two lines did
## not even read as the same snapshot.
##
## Adversarial: the trap is a verdict that is technically present but useless.
## So the checks are that gone and unmountable are counted APART (they are
## opposite verdicts: one is Time Machine working, the other is something to
## fix), that only the second one warns, that one event produces ONE line, and
## -- the other way round -- that a clean baseline walk after every backup
## stays silent instead of growing a summary nobody needs.
t_test_index_walk_reports_its_result() {
	printf '\nA walk says what it got, and gone is not failed\n'
	rm -f "$(index_covered_file store)"

	t_eq "snap_mount's 'gone since the list was read' is 4, not a mount failure" \
		"$( ( # shellcheck disable=SC2329  # called by snap_mount
		      mount_apfs() { printf 'mount_apfs: No such file or directory\n' >&2; return 1; }
		      # shellcheck disable=SC2329
		      snap_names() { printf 'something-else\n'; }
		      snap_mount store 2026-08-20-155805 60 "indexer" "$T_ROOT/wv.mp" \
		        >/dev/null 2>&1; echo $?) )" "4"

	_wv_one=$( ( # shellcheck disable=SC2329
	             snap_mount() { warn "2026-08-20_1558.05: gone from 'store' since the list was read"; return 4; }
	             index_one store 2026-08-20-155805; printf 'rc=%s\n' "$?" ) 2>&1 )
	t_eq "index_one hands the 4 on, so a walk can tell the two apart" \
		"$(printf '%s\n' "$_wv_one" | count_match 'rc=4')" "1"
	t_eq "...and says nothing of its own: one event, one line" \
		"$(printf '%s\n' "$_wv_one" | count_match 'mount failed')" "0"

	## every snapshot thinned away under the walk
	_wv_gone=$( ( OPT_ALL=1
		# shellcheck disable=SC2329
		tm_backup_running() { return 1; }
		# shellcheck disable=SC2329
		snap_mount() { return 4; }
		# shellcheck disable=SC2329
		snap_umount() { return 0; }
		cmd_index store ) 2>&1 )
	t_eq "the walk reports what it got, counting the ones that were gone" \
		"$(printf '%s\n' "$_wv_gone" | count_match 'gone before the walk reached them')" "1"
	t_eq "...as information, not a warning: thinning is the disk working" \
		"$(printf '%s\n' "$_wv_gone" | count_match ' >>> store: indexed 0 of ')" "1"
	t_eq "...and it does not call them mount failures" \
		"$(printf '%s\n' "$_wv_gone" | count_match 'could not be mounted')" "0"
	t_eq "...and names the one command that picks up what is still there" \
		"$(printf '%s\n' "$_wv_gone" | count_match 'again picks up what is still there')" "1"

	## the same walk, but the mounts really failed
	_wv_fail=$( ( OPT_ALL=1
		# shellcheck disable=SC2329
		tm_backup_running() { return 1; }
		# shellcheck disable=SC2329
		snap_mount() { return 1; }
		# shellcheck disable=SC2329
		snap_umount() { return 0; }
		cmd_index store ) 2>&1 )
	t_eq "a mount that really failed is counted as that" \
		"$(printf '%s\n' "$_wv_fail" | count_match 'could not be mounted')" "1"
	t_eq "...and warns, at any count: it is something to fix" \
		"$(printf '%s\n' "$_wv_fail" | count_match ' !!! store: indexed 0 of ')" "1"
	t_eq "...and is not reported as thinning" \
		"$(printf '%s\n' "$_wv_fail" | count_match 'gone before the walk reached them')" "0"

	## and the quiet path: the baseline walk runs after EVERY backup
	_wv_ok=$( ( # shellcheck disable=SC2329
		snap_mount() { return 0; }
		# shellcheck disable=SC2329
		snap_umount() { return 0; }
		# shellcheck disable=SC2329
		index_one() { return 0; }
		cmd_index store ) 2>&1 )
	t_eq "a clean baseline walk adds no summary nobody asked for" \
		"$(printf '%s\n' "$_wv_ok" | count_match 'store: indexed ')" "0"

	rm -f "$(index_covered_file store)"
}

## A snapshot my-tm mounts is a VOLUME: without nobrowse it lands on the
## desktop. Adversarial: not "does nobrowse appear somewhere" -- one call that
## forgets is one icon -- but "is there any mount_apfs without it", and the
## echoed command must carry the same options as the executed one, or -V shows
## a command nobody ran. The sparsebundle path got this right (hdiutil
## -nobrowse) two functions away, which is what makes the omission a slip.
t_test_snapshot_mounts_are_nobrowse() {
	printf '\nA snapshot my-tm mounts does not land on the desktop\n'
	snap_mount store 2026-08-20-155805 60 "" "$T_ROOT/nb.mp" >/dev/null 2>&1
	t_eq "no mount_apfs call omits nobrowse" \
		"$(awk '/mount_apfs/ && !/-o nobrowse/ {n++} END {print n+0}' "$(t_calls)")" "0"
	t_eq "...and one did ask for it" \
		"$(awk '/mount_apfs -o nobrowse -s/ {n++} END {print (n ? "yes" : "no")}' "$(t_calls)")" "yes"
	# shellcheck disable=SC2016  # the source line is matched literally
	t_eq "the -V echo carries the same options as the call" \
		"$(sed -n '/^snap_mount() {$/,/^}$/p' "$T_MYTM" |
			count_match 'run_echo mount_apfs -o nobrowse -s')" "1"
	snap_umount "$T_ROOT/nb.mp" >/dev/null 2>&1
}

## Increment names are CLAIMED, not found. Adversarial: the bug is invisible
## to any test that claims once -- it needs two claims with nothing written in
## between, which is exactly the window two live indexers sit in. Scanning for
## the first name that does not exist hands both of them the same one.
t_test_increment_names_are_claimed() {
	printf '\nTwo indexers never claim one increment name\n'
	_ci_d="$T_ROOT/claim"; mkdir -p -- "$_ci_d"
	_ci_a=$(index_claim_increment "$_ci_d" store)
	_ci_b=$(index_claim_increment "$_ci_d" store)
	t_ne "a second claim, before either is written, gets another name" "$_ci_a" "$_ci_b"
	t_eq "the first is 00" "${_ci_a##*/}" "store.inc.00.db"
	t_eq "the second is 01" "${_ci_b##*/}" "store.inc.01.db"
	_ci_n=0
	while [ "$_ci_n" -lt 100 ]; do
		: >"$_ci_d/store.inc.$(printf '%02d' "$_ci_n").db"
		_ci_n=$(( _ci_n + 1 ))
	done
	t_eq "with every name taken it refuses instead of spinning" \
		"$(index_claim_increment "$_ci_d" store >/dev/null 2>&1; echo $?)" "1"
	rm -rf "$_ci_d"
}

## "idle" while a walk waits for a backup is the tool stating something that
## is not true -- nothing is mounted during the wait, which is where status
## reads "walking now" from. Adversarial: the marker must not outlive its run,
## because a status stuck on "waiting" for ever is worse than one saying idle.
t_test_status_says_waiting_not_idle() {
	printf '\nA walk waiting for a backup does not read as idle\n'
	_sw_f=$(index_waiting_file store)
	mkdir -p -- "$(dirname "$_sw_f")"
	printf '%s %s\n' "$$" "$(( $(now_epoch) - 120 ))" >"$_sw_f"
	t_eq "a live wait is reported, with its age" \
		"$(_sw_a=$(index_waiting_age store)
		   [ "${_sw_a:-0}" -ge 120 ] && [ "${_sw_a:-0}" -lt 180 ] && echo ok || echo "${_sw_a:-none}")" "ok"
	printf '%s %s\n' "999999" "$(( $(now_epoch) - 120 ))" >"$_sw_f"
	t_eq "a marker whose run is gone is ignored" \
		"$(index_waiting_age store >/dev/null 2>&1; echo $?)" "1"
	rm -f "$_sw_f"
	t_eq "...and so is no marker at all" \
		"$(index_waiting_age store >/dev/null 2>&1; echo $?)" "1"
	# shellcheck disable=SC2016  # the source line is matched literally
	t_eq "status asks before it is allowed to say idle" \
		"$(sed -n '/^cmd_status() {$/,/^}$/p' "$T_MYTM" |
			count_match 'elif _ixw=$(index_waiting_age')" "1"
}

## macOS refusing the Time Machine volume is a GRANT problem, not a mount
## problem, and it is the same answer for every snapshot. Adversarial: the way
## this hurt was not an error nobody saw -- each refusal WAS printed -- it was
## that the run looked busy for hours and indexed nothing, because the walk
## treated 57 identical refusals as 57 unrelated mount failures. So the checks
## are: is it NAMED, and does the walk STOP; and, the other way round, an
## ordinary mount failure must still be just that and not end the run.
t_test_location_failures_stop_the_walk() {
	printf '\nWhat is wrong with the LOCATION stops the walk, by name\n'
	_fa_err="mount_apfs: volume could not be mounted: Operation not permitted"
	_fa_out=$( (
		# shellcheck disable=SC2329  # called by snap_mount
		mount_apfs() { printf '%s\n' "$_fa_err" >&2; return 1; }
		snap_mount store 2026-08-20-155805 60 "indexer" "$T_ROOT/fa.mp"
		printf 'rc=%s\n' "$?" ) 2>&1 )
	t_eq "snap_mount names the refusal, not this one snapshot" \
		"$(printf '%s\n' "$_fa_out" | count_match 'macOS refused the snapshot mount')" "1"
	## it may not claim WHICH grant: an EPERM from mount_apfs does not say,
	## and on an external disk Removable Volumes is the other candidate
	t_eq "...and names Full Disk Access as the usual cause, not as the finding" \
		"$(printf '%s\n' "$_fa_out" | count_match 'Usually Full Disk Access')" "1"
	t_eq "...so it never states it as fact" \
		"$(printf '%s\n' "$_fa_out" | count_match 'Full Disk Access is missing')" "0"
	t_eq "...and answers 3, which belongs to the location" \
		"$(printf '%s\n' "$_fa_out" | count_match 'rc=3')" "1"

	t_eq "index_one hands that 3 on instead of flattening it to a failure" \
		"$( ( # shellcheck disable=SC2329
		      snap_mount() { return 3; }
		      index_one store 2026-08-20-155805 >/dev/null 2>&1; echo $?) )" "3"

	## the walk: ONE snapshot attempted, then it stops
	rm -f "$(index_covered_file store)"
	_fa_walk=$( ( OPT_ALL=1
		# shellcheck disable=SC2329
		tm_backup_running() { return 1; }
		# shellcheck disable=SC2329
		snap_mount() { return 3; }
		# shellcheck disable=SC2329
		snap_umount() { return 0; }
		cmd_index store ) 2>&1 )
	t_eq "the walk stops at the first refusal instead of trying every snapshot" \
		"$(printf '%s\n' "$_fa_walk" | count_match 'indexing ')" "1"
	t_eq "...and says why it stopped" \
		"$(printf '%s\n' "$_fa_walk" | count_match 'stopping -- nothing here can be indexed')" "1"

	## an ordinary mount failure is still one snapshot's problem
	_fa_one=$( ( OPT_ALL=1
		# shellcheck disable=SC2329
		tm_backup_running() { return 1; }
		# shellcheck disable=SC2329
		snap_mount() { return 1; }
		# shellcheck disable=SC2329
		snap_umount() { return 0; }
		cmd_index store ) 2>&1 )
	t_eq "a plain mount failure does not end the walk" \
		"$(printf '%s\n' "$_fa_one" | count_match 'stopping -- nothing here can be indexed')" "0"

	## the OTHER cause of the same verdict: the disk is simply not there any
	## more. Adversarial: it must not be confused with the snapshot having been
	## thinned away, which belongs to one snapshot and the walk must survive it
	_fa_gone=$( (
		# shellcheck disable=SC2329
		mount_apfs() { printf 'mount_apfs: No such file or directory\n' >&2; return 1; }
		# shellcheck disable=SC2329
		loc_reachable() { return 1; }
		snap_mount store 2026-08-20-155805 60 "indexer" "$T_ROOT/fg.mp"
		printf 'rc=%s\n' "$?" ) 2>&1 )
	t_eq "a location that is gone says so, naming the disk" \
		"$(printf '%s\n' "$_fa_gone" | count_match 'gone -- the disk is no longer attached')" "1"
	t_eq "...with the same verdict 3, so the walk stops" \
		"$(printf '%s\n' "$_fa_gone" | count_match 'rc=3')" "1"
	rm -f "$(index_covered_file store)"
}

## A row with nothing in it used to be a wall of "-": no snapshots, no span, no
## last backup, and no way to tell whether the store was empty, unreadable, or
## simply never opened -- which is exactly what was asked about a registered
## sparsebundle. Each empty row now carries a number, answered under the table
## with the reason AND the command that fills it in.
## Adversarial: a row that HAS a cached table must keep its plain "?" and cost
## no footnote, or every away-disk grows a pointless number; and the numbers in
## the cells must match the answers under the table when there are several.
## What the reader asked of the status table: the DESTINATION in full (it was
## cut at 30 characters), the answers under the table starting with their mark
## instead of "-->", and each mark saying what removes it. Two marks that had
## a way out are gone altogether: an image that is ALREADY attached is read
## live (nothing is opened for that), and `local`'s space is the Data volume
## its snapshots live on, not a footnote on every Mac.
t_test_status_marks_guide_the_reader() {
	printf '\nThe status table is whole, and every mark says what removes it\n'
	_mg_save=$(cat "$T_ROOT/cache/locations.tsv")
	_mg_long="/Volumes/a-destination-name-well-over-thirty-characters/deep"
	printf 'longdest\t%s\t\n' "$_mg_long" >>"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	_mg_out=$(cmd_status 2>&1)
	t_match "a long destination is shown in full" "$_mg_out" "$_mg_long"
	t_match "the status table starts in column one" "$_mg_out" "^LOC "
	t_eq "no answer under the table starts with -->" \
		"$(printf '%s\n' "$_mg_out" | grep -cE '^ --> ([?]|[¹²³⁴⁵⁶⁷⁸⁹⁰])')" "0"
	t_ne "local shows the Data volume's space, not a mark" \
		"$(printf '%s\n' "$_mg_out" | awk '/^local /' | t_count_re '/[0-9.]+[KMGT]')" "0"
	printf '%s\n' "$_mg_save" >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop

	## an image already attached is read live: no "?" for it
	_mg_img="$T_ROOT/live.sparsebundle"; mkdir -p "$_mg_img"; : >"$_mg_img/Info.plist"
	printf 'liveimg\t%s\t\n' "$_mg_img" >>"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	printf 'liveimg\t2025-01-01-000000\t1735689600\tlive01\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add
	_mg_detall=$(cmd_status 2>&1)
	_mg_det=$(printf '%s\n' "$_mg_detall" | awk '/^liveimg /')
	t_match "(detached, it is the table as last read: ?)" "$_mg_det" "[0-9]d[?]"
	t_match "its ? line goes straight from the cause to the remedy" "$_mg_detall" \
		"^? liveimg: the table as last read -- the sparsebundle is not attached[.] To see it live: "
	# shellcheck disable=SC2329  # the redefinition is what makes it "attached"
	_mg_att=$( ( image_mountpoint() { printf '%s\n' "$T_ROOT/store"; }
	             image_attach() { printf '%s\n' "$T_ROOT/store"; }
	             cmd_status ) 2>&1 | awk '/^liveimg /')
	t_eq "attached, it is read live: no ?" "$(printf '%s' "$_mg_att" | t_count_re '[0-9][dhm][?]')" "0"
	t_match "(and the live table is really there)" "$_mg_att" "2026-08-20"
	printf '%s\n' "$_mg_save" >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	rm -rf "$_mg_img"
}

## "Is there really no way to know if this sparsebundle was updated other than
## opening it?" There is, twice over, and neither attaches anything: Time
## Machine keeps its list of snapshots BESIDE the image
## (com.apple.TimeMachine.SnapshotHistory.plist), and a bundle whose files are
## all older than the moment its table was read still holds that table. Its
## Results.plist says whether a backup into it is Running -- and for how long
## nothing has been written.
## Adversarial: the plist must WIN over a cache that still lists a thinned
## snapshot; a write after the read must bring the "?" back; an unchanged
## bundle must cost ls no attach while a changed one still gets one; and a
## Running that is still writing must not be called interrupted.
t_img_plist() {                 # <bundle> <name> <completion date> ...
	_tip_f="$1/com.apple.TimeMachine.SnapshotHistory.plist"; shift
	{
		printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">\n<dict>\n<key>Snapshots</key>\n<array>\n'
		while [ "$#" -ge 2 ]; do
			printf '<dict>\n<key>com.apple.backupd.SnapshotCompletionDate</key>\n<date>%s</date>\n' "$2"
			printf '<key>com.apple.backupd.SnapshotName</key>\n<string>%s.backup</string>\n</dict>\n' "$1"
			shift 2
		done
		printf '</array>\n</dict>\n</plist>\n'
	} >"$_tip_f"
}
t_img_results() {               # <bundle> <true|false> <percent>
	printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">\n<dict>\n<key>Progress</key>\n<dict>\n<key>Percent</key>\n<real>%s</real>\n</dict>\n<key>Running</key>\n<%s/>\n</dict>\n</plist>\n' \
		"$3" "$2" >"$1/com.apple.TimeMachine.Results.plist"
}
t_test_image_read_without_attaching() {
	printf '\nAn image is read from its own files, never by attaching it\n'
	_ra_save=$(cat "$T_ROOT/cache/locations.tsv")
	## an hdiutil that RECORDS an attach (and fails it): the default stub keeps
	## no record, and a "nothing was attached" would then hold whatever ran
	_ra_h="$(t_stub_dir)/hdiutil"
	{ printf '#!/bin/sh\n'; printf 'printf "hdiutil %%s\\n" "$*" >>"%s"\n' "$(t_calls)"; printf 'exit 1\n'; } >"$_ra_h"
	chmod 0755 "$_ra_h"
	: >"$(t_calls)"
	_ra_img="$T_ROOT/beside.sparsebundle"; mkdir -p "$_ra_img/bands"
	: >"$_ra_img/Info.plist"; : >"$_ra_img/bands/0"
	printf 'besideimg\t%s\t\n' "$_ra_img" >>"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop

	## the snapshot list beside the image: real dates, converted without date(1)
	t_img_plist "$_ra_img" 2024-02-29-130000 2024-02-29T12:00:00Z \
		2025-09-26-083307 2025-09-26T06:33:07Z
	t_eq "a completion date is the epoch date(1) gives (on a leap day)" \
		"$(image_history besideimg "$_ra_img" | awk -F'\t' '$2 == "2024-02-29-130000" {print $3}')" \
		"$(date -j -u -f '%Y-%m-%d %H:%M:%S' '2024-02-29 12:00:00' '+%s')"
	t_eq "(and one after it)" \
		"$(image_history besideimg "$_ra_img" | awk -F'\t' '$2 == "2025-09-26-083307" {print $3}')" "1758868387"
	## the cache still lists a snapshot that has since been thinned away
	printf 'besideimg\t2023-01-01-000000\t1672531200\tthin01\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add
	_ra_out=$(cmd_status 2>&1)
	_ra_row=$(printf '%s\n' "$_ra_out" | awk '/^besideimg /')
	t_match "the row comes from the list beside the image" "$_ra_row" "besideimg .* 2 .*2024-02-29[.][.]2025-09-26"
	t_eq "(so it is today's: no ?)" "$(printf '%s' "$_ra_row" | t_count_re '[0-9][dhm][?]')" "0"
	t_eq "(and nothing under the table about it)" \
		"$(printf '%s\n' "$_ra_out" | t_count_re '^[?¹²³⁴⁵⁶⁷⁸⁹] besideimg:')" "0"
	t_eq "and nothing was attached for it" "$(grep -c 'hdiutil attach' "$(t_calls)")" "0"
	rm -f "$_ra_img/com.apple.TimeMachine.SnapshotHistory.plist"

	## no list beside it: the dates of its files decide
	_ra_old=$(( $(now_epoch) - 7200 ))
	find "$_ra_img" -exec touch -t "$(date -j -f '%s' "$_ra_old" '+%Y%m%d%H%M.%S')" {} +
	_ra_det=$(cmd_status 2>&1 | awk '/^besideimg /')
	t_match "never read (no stamp): the table as last read, ?" "$_ra_det" "[0-9]d[?]"
	image_read_stamp "$_ra_img" $(( _ra_old + 60 ))
	_ra_det=$(cmd_status 2>&1 | awk '/^besideimg /')
	t_eq "nothing written since it was read: no ?" "$(printf '%s' "$_ra_det" | t_count_re '[0-9][dhm][?]')" "0"
	t_match "(and the table is really there)" "$_ra_det" "besideimg .* 1 "
	: >"$T_ROOT/calls.log"
	( CACHE_TTL=0; snapshots_get besideimg >/dev/null 2>&1 )
	t_eq "ls: an expired cache of an unchanged bundle attaches nothing" \
		"$(grep -c 'hdiutil attach' "$(t_calls)")" "0"

	touch "$_ra_img/bands/0"
	_ra_det=$(cmd_status 2>&1 | awk '/^besideimg /')
	t_match "a band written after the read: the ? is back" "$_ra_det" "[0-9]d[?]"
	: >"$T_ROOT/calls.log"
	( CACHE_TTL=0; snapshots_get besideimg >/dev/null 2>&1 )
	t_ne "(and ls reads it again)" "$(grep -c 'hdiutil attach' "$(t_calls)")" "0"
	## a read records when it began, so the next status needs nothing
	rm -f "$T_ROOT/cache/read.$(slug "$_ra_img")"
	# shellcheck disable=SC2329  # the redefinition is what makes the read work
	( image_attach() { printf '%s\n' "$T_ROOT/store"; }; CACHE_TTL=0; snapshots_get besideimg >/dev/null 2>&1 )
	[ -f "$T_ROOT/cache/read.$(slug "$_ra_img")" ] && _ra_s=stamp || _ra_s=none
	t_eq "a read leaves its stamp" "$_ra_s" "stamp"
	( image_unchanged_since_read "$_ra_img" ) && _ra_u=unchanged || _ra_u=changed
	t_eq "(and the bundle counts as unchanged since)" "$_ra_u" "unchanged"

	## what Time Machine last said about a backup into it
	t_img_results "$_ra_img" true 0.8838
	touch -t "$(date -j -f '%s' "$(( $(now_epoch) - 3 * 86400 ))" '+%Y%m%d%H%M.%S')" \
		"$_ra_img/com.apple.TimeMachine.Results.plist" "$_ra_img/bands/0"
	_ra_out=$(cmd_status 2>&1)
	t_match "a Running that has written nothing for days is called out" "$_ra_out" \
		"besideimg: Time Machine says Running 88% (since 3d! interrupted ?)"
	touch "$_ra_img/bands/0"
	_ra_out=$(cmd_status 2>&1)
	t_match "a band written just now: it is running, not interrupted" "$_ra_out" \
		"besideimg: Time Machine says Running 88% (since 0m)"
	t_eq "(no ! and no interrupted)" "$(printf '%s\n' "$_ra_out" | count_match 'interrupted ?')" "0"
	t_img_results "$_ra_img" false 0
	t_eq "not Running: nothing to say" \
		"$(cmd_status 2>&1 | count_match 'besideimg: Time Machine says')" "0"

	rm -f "$_ra_h"
	printf '%s\n' "$_ra_save" >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	rm -rf "$_ra_img" "$T_ROOT/cache/read.$(slug "$_ra_img")"
}

## `my-tm /Use<TAB>` completed nothing: the first word was offered commands
## and handles only, although a bare <PATH> there is lookup. And the command
## list was typed by hand and had drifted from --help (--cached, --eject,
## --no-eject and --version missing). Adversarial: the lists are compared to
## what --help names, both ways, and the zsh function is RUN -- with the
## completion builtins replaced by recorders -- for a first word that is a path.
t_test_completion_follows_help() {
	printf '\nThe completion offers what --help names, and a path in any position\n'
	_cf_help=$(help_options)
	t_eq "(--help names a real list)" \
		"$(printf '%s\n' "$_cf_help" | awk '$0 == "--cached" || $0 == "--eject" {n++} END {print n+0}')" "2"
	t_eq "zsh offers exactly the options --help names" \
		"$(completion_zsh | sed -nE "s/^ *'(--[a-z][a-z-]*):.*/\1/p" | LC_ALL=C sort -u)" "$_cf_help"
	t_eq "bash too" \
		"$(completion_bash | sed -n '/local cmds="/,/"$/p' | tr -s ' "' '\n' | grep -E '^--[a-z]' | LC_ALL=C sort -u)" "$_cf_help"
	t_eq "and exactly the commands there are" \
		"$(completion_zsh | sed -nE "s/^ *'([a-z][a-z-]*):.*/\1/p" | LC_ALL=C sort -u)" \
		"$(t_commands_sorted)"
	if command -v zsh >/dev/null 2>&1; then
		completion_zsh >"$T_ROOT/_my-tm"
		# shellcheck disable=SC2016  # expanded by the zsh it is handed to
		_cf_run='_describe() { print -rn -- "commands "; }
			_alternative() { print -rn -- "$*"; }
			my-tm() { print store; }
			PREFIX=$1; CURRENT=2; . "$2"'
		t_match "a first word that is a path completes to files" \
			"$(zsh -fc "$_cf_run" zsh /Use "$T_ROOT/_my-tm")" "files:path:_files"
		t_match "(and to a handle, too)" \
			"$(zsh -fc "$_cf_run" zsh st "$T_ROOT/_my-tm")" "handles:location:(store)"
		t_eq "a word with a dash completes to options only" \
			"$(zsh -fc "$_cf_run" zsh --ca "$T_ROOT/_my-tm")" "commands "
		rm -f "$T_ROOT/_my-tm"
	else
		t_skip "a first word that is a path completes to files" "no zsh"
	fi
}

## Footnote marks are superscript digits ("-¹", "¹ horse: ..."), and they
## exposed a real bug: this awk counts BYTES, so a 2-byte "¹" -- or a path
## with an umlaut -- was padded one column short and pushed its row out of
## line. Adversarial: every line must come out the same width in CHARACTERS
## when the last column is the same, whatever multi-byte cell sits before it.
t_test_superscript_marks_and_alignment() {
	printf '\nFootnote marks are superscript, and the table stays aligned\n'
	t_eq "numbers become superscript digits" "$(superscript 1) $(superscript 12) $(superscript 90)" "¹ ¹² ⁹⁰"
	_sa_raw=$(cmd_status 2>&1)
	t_match "a cell carries a superscript mark" "$_sa_raw" "[-]¹"
	t_match "and its answer starts with it" "$_sa_raw" "^¹ "
	t_eq "no (n) is left" "$(printf '%s\n' "$_sa_raw" | t_count_re '-[(][0-9]+[)]')" "0"

	_sa_tbl=$(printf 'A\tLAST\tDEST\tE\nx\t-\t/Volumes/plain\tz\nyy\t-¹\t/Volumes/Größe\tz\nzz\t26d?\t/Volumes/Ω\tz\n' | table_align "lrll")
	_sa_w=$(printf '%s\n' "$_sa_tbl" | perl -CSD -ne 'chomp; print length($_), "\n"' | sort -u | tr '\n' ' ')
	t_eq "every row is the same width in characters" "$(printf '%s' "$_sa_w" | wc -w | tr -d ' ')" "1"
	t_eq "(and the multi-byte cells really were there)" \
		"$(printf '%s\n' "$_sa_tbl" | count_match 'Größe')" "1"
	t_eq "a table starts in column one: no row begins with a space" \
		"$(printf '%s\n' "$_sa_tbl" | t_count_re '^ ')" "0"
	t_eq "(and its first cell is really at the start)" \
		"$(printf '%s\n' "$_sa_tbl" | t_count_re '^yy ')" "1"
}

## A detached disk's USED/FREE said "cannot be measured" while the footer, two
## lines down, still quoted its free space from the usage series. The cell now
## shows that last measurement marked "??", and the legend says what "??" and
## "?" mean and HOW OLD the measurement is. Adversarial: a disk never measured
## must keep its note -- a "??" with no number behind it would be invented.
t_test_status_remembered_space() {
	printf '\nA detached disk shows its space as last measured, marked ??\n'
	_rs_uf="$(cache_write_dir)/usage.ejectedstore.tsv"
	rm -f "$_rs_uf"
	_rs_out=$(cmd_status 2>&1 | t_unsup)
	t_eq "never measured: no ?? is invented" \
		"$(printf '%s\n' "$_rs_out" | awk '/^ejectedstore /' | t_count_re '[?][?]')" "0"
	t_match "and the cell keeps its note" "$(printf '%s\n' "$_rs_out" | awk '/^ejectedstore /')" "[-]([0-9])"

	need_dir "$(dirname "$_rs_uf")"
	printf '%s\t%s\t%s\t1\t-\n' "$(( $(now_epoch) - 90000 ))" 3950000000000 2050000000000 >"$_rs_uf"
	_rs_out=$(cmd_status 2>&1)
	_rs_row=$(printf '%s\n' "$_rs_out" | awk '/^ejectedstore /')
	t_match "measured before: the value is shown, marked ??" "$_rs_row" "/[0-9.]*[KMGT][?][?]"
	t_match "a line says what the ?? means for that row" "$_rs_out" "^?? ejectedstore: the space as measured"
	t_match "and how old that measurement is" "$_rs_out" "measured 1d ago"
	t_match "and what removes it" "$_rs_out" "attach the destination and it is measured live"
	## REGRESSION (macado, 2026-11-30): beside '?? timemachine: the space as
	## measured 3d ago' the row's note said 'nothing was ever read from it' --
	## the space WAS read; only the snapshots never were
	t_eq "a measured space is never called unread" \
		"$(printf '%s\n' "$_rs_out" | t_count_re 'ejectedstore: .*nothing was ever read')" "0"
	t_match "the note names what was never read: the snapshots" "$_rs_out" "ejectedstore: the destination is not attached and its snapshots were never listed"

	## a remembered TABLE is marked ? -- and that is explained too
	_rs_save=$(cat "$T_ROOT/cache/locations.tsv")
	printf 'awaystore\t/Volumes/NotHereAtAll\t\n' >>"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	printf 'awaystore\t2026-01-01-000000\t1767225600\taway77\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add
	_rs_q=$(cmd_status 2>&1)
	## a detached disk with a remembered table but no space ever measured: the
	## other branch -- its space gets a note of its own, still never a "??"
	t_eq "remembered table, space never measured: still no ?? invented" \
		"$(printf '%s\n' "$_rs_q" | t_unsup | awk '/^awaystore /' | t_count_re '[?][?]')" "0"
	t_match "(its space has a note of its own)" \
		"$(printf '%s\n' "$_rs_q" | t_unsup | awk '/^awaystore /')" "[-][(][0-9][0-9]*[)]"
	t_match "a ? in the table is explained too, on a line of its own" "$_rs_q" "^? awaystore: the table as last read"
	t_match "with what removes it" "$_rs_q" "attach it (or mount it) and it is read live"
	printf '%s\n' "$_rs_save" >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	rm -f "$_rs_uf"
}

## REGRESSION: the suite, run without a terminal (by an agent, by cron), sent
## REAL notifications about its fake stores -- a dozen alerts that a newest
## backup was 652h old, which the fixture's is on purpose, and that
## /tmp/my-tm.test.*/cache was not excluded from Time Machine. Adversarial:
## the notifier is a sentinel that records being called, and the osascript
## fallback is watched too.
t_test_suite_never_notifies_a_person() {
	printf '\nThe test suite never notifies a person\n'
	_sn_sent="$T_ROOT/sentinel.called"; rm -f "$_sn_sent"
	_sn_nc="$NOTIFY_CMD"
	NOTIFY_CMD="$T_ROOT/sentinel.sh"
	printf '#!/bin/sh\necho called >>"%s"\n' "$_sn_sent" >"$NOTIFY_CMD"
	chmod 0755 "$NOTIFY_CMD"
	: >"$MY_TM_NOTIFY_LOG"
	# shellcheck disable=SC2329  # the redefinition is what forces "headless"
	( health_is_headless() { return 0; }
	  HEALTH_RC=2; HEALTH_PROBLEMS=1; HEALTH_FIRST_FAIL="store: newest backup is 652h old"
	  health_notify_headless )
	t_eq "a headless health run inside the suite reaches no notifier" \
		"$([ -f "$_sn_sent" ] && echo called || echo quiet)" "quiet"
	t_match "it lands in the suite's own log instead" "$(cat "$MY_TM_NOTIFY_LOG")" "652h old"
	# shellcheck disable=SC2016  # single quotes on purpose: the CHILD shell must expand it
	t_eq "the switch is exported, so a my-tm the suite starts obeys it too" \
		"$(dash -c 'printf %s "${MY_TM_NOTIFY_LOG:-}"')" "$MY_TM_NOTIFY_LOG"

	## and with no notifier configured, the osascript fallback stays silent too
	NOTIFY_CMD=""
	: >"$(t_calls)"
	notify "fallback check" >/dev/null 2>&1
	t_eq "nor does the osascript fallback run" "$(grep -c '^osascript' "$(t_calls)")" "0"
	NOTIFY_CMD="$_sn_nc"; rm -f "$T_ROOT/sentinel.sh" "$_sn_sent"
}

## D. my-tm's ssh became the connection MASTER (the user's ssh config says
## ControlMaster auto, with no ControlPersist); the user then opened their own
## ssh to that host, which rode on it, and a master cannot exit while a session
## rides on it -- a status sat for ten minutes after ada had long finished.
## Checked two ways: every ssh/scp line in the source carries the option (so a
## new call cannot slip in beside the helpers), and every call really made has it.
t_test_ssh_never_becomes_a_master() {
	printf '\nNo ssh my-tm starts becomes a connection master\n'
	_sm_t=$(grep -n '^t_setup()' "$T_MYTM" | cut -d: -f1)
	_sm_bad=$(awk -v t="$_sm_t" '
		NR >= t { exit }
		/^[[:space:]]*#/ { next }
		/(^|[{;&|(]|if |run_traced |! )[[:space:]]*ssh -G[[:space:]]/ { next }   # prints the config, connects nowhere
		/(^|[{;&|(]|if |run_traced |! )[[:space:]]*(ssh|scp)[[:space:]]/ {
			line = $0; n = NR
			while (line ~ /\\$/ && (getline nx) > 0) line = line nx
			if (line !~ /ControlMaster=no/ || line !~ /ClearAllForwardings=yes/) print n ": " line
		}' "$T_MYTM")
	t_eq "every ssh and scp in the source is kept from becoming a master, and from the user's forwards" "$_sm_bad" ""

	: >"$(t_calls)"
	( RUN_CACHE=0; remote_reachable host1 ) >/dev/null 2>&1
	( remote_find_my_tm host1 ) >/dev/null 2>&1
	( remote_run remote ls /x ) >/dev/null 2>&1
	_sm_made=$(grep '^ssh ' "$(t_calls)")
	t_ne "(the calls were made)" "$(printf '%s\n' "$_sm_made" | count_lines)" "0"
	t_eq "every ssh actually run carries ControlMaster=no" \
		"$(printf '%s\n' "$_sm_made" | grep -vc 'ControlMaster=no')" "0"
	t_eq "and none of them reads the terminal" \
		"$(printf '%s\n' "$_sm_made" | grep -vc -- '-n ')" "0"
	## ada's ssh config forwards VNC (5900) and a SOCKS port: a tool's call
	## must neither take them nor fail on them
	t_eq "and none sets up the user's port forwards" \
		"$(printf '%s\n' "$_sm_made" | grep -vc 'ClearAllForwardings=yes')" "0"
}

## C. A status on horse asked ada to ls a sparsebundle there, which opened it:
## the "instant" status waited 2m46s. A status asks for the far side's CACHED
## table only; anything else that asks may still open it.
t_test_status_asks_remotes_for_their_cache() {
	printf '\nA status never makes another Mac open a store\n'
	_sc_stub="$(t_stub_dir)/ssh"
	cp "$_sc_stub" "$T_ROOT/ssh.orig"
	## this test empties the snapshot cache to make each read go to the
	## remote; the tests after it depend on what was in it, so it goes back
	_sc_cf=$(snapshots_cache_file)
	rm -f "$T_ROOT/cache.save"
	[ -f "$_sc_cf" ] && cp -p "$_sc_cf" "$T_ROOT/cache.save"
	{
		printf '#!/bin/sh\n'
		printf 'printf "ssh %%s\\n" "$*" >>"%s"\n' "$(t_calls)"
		printf '%s\n' 'case "$*" in *" true") exit 0 ;; esac'
		printf '%s\n' 'printf "[\n  {\"location\": \"x\", \"snapshot\": \"2026-02-03-040506\"}\n]\n"'
		printf 'exit 0\n'
	} >"$_sc_stub"
	chmod 0755 "$_sc_stub"

	: >"$(t_calls)"
	rm -f "$(snapshots_cache_file)"
	cmd_status >/dev/null 2>&1
	t_match "a status asks the remote for its cached table" \
		"$(grep ' ls ' "$(t_calls)")" "[-][-]cached ls"

	## the other way round: a plain ls of the remote may open it -- asked for
	: >"$(t_calls)"
	rm -f "$(snapshots_cache_file)"
	( STATUS_READ=0; cmd_ls remote ) >/dev/null 2>&1
	t_eq "an explicit ls of the remote does not restrict it" \
		"$(grep ' ls ' "$(t_calls)" | grep -c -- '--cached')" "0"

	cp "$T_ROOT/ssh.orig" "$_sc_stub"; chmod 0755 "$_sc_stub"; rm -f "$T_ROOT/ssh.orig"

	## and the answering side opens nothing: an image with a cached table is
	## listed from it, and hdiutil is never asked to attach anything
	_sc_img="$T_ROOT/cachedonly.sparsebundle"; mkdir -p "$_sc_img/bands"
	: >"$_sc_img/Info.plist"
	_sc_save=$(cat "$T_ROOT/cache/locations.tsv")
	printf 'cimg\t%s\t\n' "$_sc_img" >>"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	printf 'cimg\t2026-01-01-000000\t1767225600\tcimg01\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add
	## STALE, so that anything but --cached would go and open the image to
	## rescan it -- a fresh cache is answered from without opening anyway, and
	## would prove nothing about --cached
	touch -t 202001010000 "$(snapshots_cache_file)"
	_sc_h="$(t_stub_dir)/hdiutil"
	{ printf '#!/bin/sh\n'; printf 'printf "hdiutil %%s\\n" "$*" >>"%s"\n' "$(t_calls)"; printf 'exit 1\n'; } >"$_sc_h"
	chmod 0755 "$_sc_h"
	: >"$(t_calls)"
	## the control: without --cached the stale table IS rescanned, which here
	## means asking hdiutil to attach -- else the next check proves nothing
	( OPT_CACHED=0; cmd_ls cimg ) >/dev/null 2>&1
	t_ne "(without --cached, the stale image is opened to rescan it)" \
		"$(grep -c 'hdiutil attach' "$(t_calls)")" "0"
	touch -t 202001010000 "$(snapshots_cache_file)"
	: >"$(t_calls)"
	_sc_out=$( ( OPT_CACHED=1; cmd_ls cimg ) 2>&1 )
	t_eq "--cached attaches nothing" "$(grep -c 'hdiutil attach' "$(t_calls)")" "0"
	t_match "and answers from the cache" "$_sc_out" "cimg01"
	rm -f "$_sc_h"
	printf '%s\n' "$_sc_save" >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	rm -rf "$_sc_img"
	if [ -f "$T_ROOT/cache.save" ]; then mv -f "$T_ROOT/cache.save" "$_sc_cf"; else rm -f "$_sc_cf"; fi
}

## The OTHER half of the same bug (#7, decided 2026-10-27): --cached stopped a
## status on horse from attaching ada's 4 TB bundle, but a plain `ls <path>`
## still attached it -- and nobody had asked it to. A store named by PATH is
## READ, never opened.
## Adversarial twice over. The cache is made STALE, so anything that does not
## refuse DOES attach -- proven by the control, the SAME table named by a
## HANDLE instead of a path. And the refusal is checked to be about OPENING a
## store, not about images or about paths: a store already attached, and a path
## that is a plain directory, both stay readable live.
t_test_path_named_store_is_never_opened() {
	printf '\nA store named by PATH is read, never opened\n'
	_bp_save=$(cat "$T_ROOT/cache/locations.tsv")
	_bp_cf=$(snapshots_cache_file)
	[ -f "$_bp_cf" ] && cp "$_bp_cf" "$T_ROOT/bp.cache.save"
	## the by-path list is this run's, shared with every other test in this
	## block: put back exactly what was in it
	_bp_ad=$(loc_adhoc_file)
	[ -f "$_bp_ad" ] && cp "$_bp_ad" "$T_ROOT/bp.adhoc.save"

	## two bundles, identical but for who names them
	_bp_reg="$T_ROOT/bpreg.sparsebundle"; mkdir "$_bp_reg"; : >"$_bp_reg/Info.plist"
	_bp_img="$T_ROOT/bypath.sparsebundle"; mkdir "$_bp_img"; : >"$_bp_img/Info.plist"
	printf 'bpreg\t%s\t\n' "$_bp_reg" >>"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	_bp_h=$(loc_resolve "$_bp_img" adhoc)
	t_eq "a path becomes a handle of its own" "$_bp_h" "path-bypath"
	printf 'bpreg\t2025-02-02-000000\t1738454400\tbpr001\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add
	printf '%s\t2025-03-03-000000\t1740960000\tbyp001\t-\t-\t-\t-\t-\tok\tData\n' "$_bp_h" | t_cache_add

	## an hdiutil that RECORDS an attach (and fails it); the suite owns none,
	## so this one is removed again at the end
	_bp_hd="$(t_stub_dir)/hdiutil"
	{ printf '#!/bin/sh\n'; printf 'printf "hdiutil %%s\\n" "$*" >>"%s"\n' "$(t_calls)"; printf 'exit 1\n'; } >"$_bp_hd"
	chmod 0755 "$_bp_hd"

	## the control: the same stale table, named by its HANDLE -- it IS opened
	touch -t 202001010000 "$_bp_cf"
	: >"$(t_calls)"
	cmd_ls bpreg >/dev/null 2>&1
	t_ne "(a handle with a stale table IS opened to rescan it)" \
		"$(grep -c 'hdiutil attach' "$(t_calls)")" "0"

	touch -t 202001010000 "$_bp_cf"
	: >"$(t_calls)"
	_bp_out=$(cmd_ls "$_bp_img" 2>&1)
	t_eq "the same store named by PATH attaches nothing" \
		"$(grep -c 'hdiutil attach' "$(t_calls)")" "0"
	t_match "and answers from the last known table" "$_bp_out" "byp001"
	t_match "saying it is not attached" "$_bp_out" "not attached"
	t_match "and why nothing was opened" "$_bp_out" "named by PATH is never opened"

	## -J is the form another Mac's status sends
	touch -t 202001010000 "$_bp_cf"
	: >"$(t_calls)"
	_bp_js=$( ( JSON=1; cmd_ls "$_bp_img" ) 2>&1 )
	t_eq "-J attaches nothing either" "$(grep -c 'hdiutil attach' "$(t_calls)")" "0"
	t_match "and marks those rows as a cached read" "$_bp_js" '"from_cache": true'

	## nothing remembered at all: the answer is "not attached", NEVER "no
	## snapshots" -- which would read as "this store is empty"
	cache_read_checked "$_bp_cf" 2>/dev/null |
		awk -F'\t' -v l="$_bp_h" '$1 != l' | cache_write_checked "$_bp_cf"
	: >"$(t_calls)"
	_bp_none=$(cmd_ls "$_bp_img" 2>&1)
	t_eq "with nothing remembered it still attaches nothing" \
		"$(grep -c 'hdiutil attach' "$(t_calls)")" "0"
	t_match "and says what is missing" "$_bp_none" "nothing is remembered about it"
	t_eq "(never \"has no snapshots\": that would read as an empty store)" \
		"$(printf '%s\n' "$_bp_none" | count_match 'has no snapshots')" "0"

	## health is a read too, so the same rule -- and it WARNS rather than
	## failing: a store nothing may open says nothing about the backup
	: >"$(t_calls)"
	_bp_hout=$(cmd_health "$_bp_img" 2>&1)
	t_eq "a health check attaches nothing either" \
		"$(grep -c 'hdiutil attach' "$(t_calls)")" "0"
	t_match "and warns instead of failing the backup" "$_bp_hout" "  >> .*not attached"

	## the rule is about OPENING one: already attached, or a plain directory,
	## and it is read live like any other store
	# shellcheck disable=SC2329  # the redefinition is what makes it "attached"
	t_eq "a store that is ALREADY attached is read live" \
		"$( ( image_mountpoint() { printf '/Volumes/bp\n'; }
		      loc_read_without_opening "$_bp_h" && echo refused || echo live ) )" "live"
	_bp_dir="$T_ROOT/bypathdir"; mkdir "$_bp_dir"
	: >"$_bp_dir/backup_manifest.plist"
	_bp_dh=$(loc_resolve "$_bp_dir" adhoc)
	t_eq "a plain directory named by path costs nothing: read live" \
		"$(loc_read_without_opening "$_bp_dh" && echo refused || echo live)" "live"

	rm -f "$_bp_hd"
	rm -rf "$_bp_reg" "$_bp_img" "$_bp_dir"
	printf '%s\n' "$_bp_save" >"$T_ROOT/cache/locations.tsv"
	if [ -f "$T_ROOT/bp.adhoc.save" ]; then
		mv -f "$T_ROOT/bp.adhoc.save" "$_bp_ad"
	else
		rm -f "$_bp_ad"
	fi
	locations_run_cache_drop
	if [ -f "$T_ROOT/bp.cache.save" ]; then mv -f "$T_ROOT/bp.cache.save" "$_bp_cf"; else rm -f "$_bp_cf"; fi
}

## A. find added THIS Mac's live-disk database to every location's search. On
## ada, a search in horse's store -- never indexed there -- listed ada's own
## /Applications as horse's history: an answer that was confidently wrong.
t_test_find_searches_only_the_stores_index() {
	printf '\nA store is searched through its own index, never this Mac'"'"'s live disk\n'
	t_eq "a backup store is not given the live-disk database" \
		"$(index_dbs store | count_match '/var/db/locate.database')" "0"
	if [ -f /var/db/locate.database ]; then
		t_eq "local, the live disk, is" \
			"$(index_dbs local | count_match '/var/db/locate.database')" "1"
	else
		t_skip "local gets the live-disk database" "/var/db/locate.database not present"
	fi
	rm -f "$(index_dir)"/store.*db "$(index_dir)/store.db"
	_fs_out=$(cmd_find 'Info.plist' store 2>&1)
	t_match "a store with no index says it was not searched" "$_fs_out" "not indexed here, so not searched: store"
	t_eq "and lists nothing as if it had been" \
		"$(printf '%s\n' "$_fs_out" | t_count_re '^/')" "0"
}

## B. `my-tm list horse`: "list" was taken as a NAME to search for, so my-tm
## printed 83,254 paths containing it. A command word without its dashes runs
## the command when it only reads, and is refused -- named -- when it changes
## things. Adversarial: a location that happens to be named like a command
## keeps its meaning, and a real search for a plain name still searches.
t_test_bare_command_words() {
	printf '\nA word that is not a command but means one is ANSWERED\n'
	## my-tm has one spelling per command. A near miss is named, in either
	## position, instead of being run silently or searched for as a file.
	t_match "'list store' names ls" "$( ( dispatch_bare list store ) 2>&1 )" "you mean .*ls"
	t_match "'store list' names it too" "$( ( dispatch_bare store list ) 2>&1 )" "you mean .*ls"
	t_match "'search' names find" "$( ( dispatch_bare search 'x*' ) 2>&1 )" "you mean .*find"
	t_match "the old 'local-snap' names fs-snap" \
		"$( ( dispatch_bare local-snap ) 2>&1 )" "you mean .*fs-snap"
	t_match "and so does 'local-snapshot'" \
		"$( ( dispatch_bare local-snapshot ) 2>&1 )" "you mean .*fs-snap"
	## ...and it does NOT run the command it names
	t_eq "(nothing is run on the way)" \
		"$( ( dispatch_bare list store ) 2>&1 | count_match 'SNAPSHOT')" "0"

	## The parser takes every exact verb itself, so dispatch_bare never sees
	## one. A destructive command is held by its own `go`, and a dashed verb
	## is answered by name.
	_bw_conf="$T_ROOT/bare.conf"
	dash "$T_MYTM" --create-config "$_bw_conf" >/dev/null 2>&1
	_bw_run() { HOME="$T_ROOT/home" MY_TM_CONFIG="$_bw_conf" dash "$T_MYTM" "$@" 2>&1; }
	t_match "'rm' reaches rm, which needs go" "$(_bw_run rm)" "the literal word go"
	t_match "and '--rm' is answered by name" "$(_bw_run --rm)" "you mean"

	## a word that already means something keeps that meaning -- a location
	## called `list` is a location, not an answer about `ls`
	_bw_save=$(cat "$T_ROOT/cache/locations.tsv")
	printf 'list\t%s/store\t\n' "$T_ROOT" >>"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	t_eq "a location named 'list' is listed, not answered" \
		"$( ( dispatch_bare list ) 2>&1 | count_match 'you mean')" "0"
	printf '%s\n' "$_bw_save" >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop

	## a plain name that is no command is still a search
	t_eq "a plain name is still searched for" \
		"$( ( dispatch_bare some-file-name ) 2>&1 | count_match 'you mean')" "0"

	## the near miss on a LOCATION name is a different thing and still works
	t_match "a location one letter off is named" "$( ( cmd_ls stroe ) 2>&1 )" "did you mean 'store'"
	t_eq "a word nowhere near one is not given a guess" \
		"$( ( cmd_ls zzzzzzzz ) 2>&1 | count_match 'did you mean')" "0"
	return 0
}

## "Every dash is explained" is a promise that rots the moment a column is
## added, so it is checked rather than remembered: every cell that is just "-"
## must be answered, either by its row's number or by a footer line naming that
## column. Adversarial: the check walks the REAL table, so a new column with no
## answer fails here rather than in front of the reader.
t_test_every_dash_is_explained() {
	printf '\nEvery "-" in the table is answered somewhere\n'
	_ed_out=$(cmd_status 2>&1 | t_unsup)
	_ed_tbl=$(printf '%s\n' "$_ed_out" | sed -n '2,$p' | sed -nE '/^( -->|[?]|\([0-9]+\))/q;p')
	_ed_head=$(printf '%s\n' "$_ed_out" | sed -n '1p')
	_ed_notes=$(printf '%s\n' "$_ed_out" | sed -n 's/^ --> //p')

	## which columns a footer line explains by name
	_ed_named=""
	printf '%s\n' "$_ed_notes" | grep -q 'INDEX and PER SNAP are -' && _ed_named="INDEX PER"

	_ed_bad=$(printf '%s\n' "$_ed_tbl" | LC_ALL=C awk -v named="$_ed_named" '
		{
			row = $0
			marked = (row ~ /\([0-9]+\)/)
			n = split(row, f, "  +")
			for (i = 1; i <= n; i++) {
				if (f[i] != "-") continue
				## a bare dash: answered by this row s number, or by a column
				## a footer line names
				if (marked) continue
				if (named != "" && (i >= 7)) continue
				print "unexplained dash in: " row
			}
		}')
	t_eq "no cell is left as a bare dash with nothing to explain it" "$_ed_bad" ""

	## and the promise the other way: a row that is fully known carries no number
	t_eq "a location with everything known has no number" \
		"$(printf '%s\n' "$_ed_tbl" | awk '/^store /' | t_count_re '[(][0-9]+[)]')" "0"
}

## add opened the store to identify it -- for a sparsebundle that is minutes
## of attaching -- counted its snapshots for one line of output, and kept
## nothing, so the location it had just added showed an empty row until
## something else read it.
t_test_add_caches_what_it_opened() {
	printf '\nAdding a location keeps what opening it cost\n'
	_ac_save=$(cat "$T_ROOT/cache/locations.tsv")
	_ac_cf=$(snapshots_cache_file)
	_ac_cache_save=""
	[ -f "$_ac_cf" ] && _ac_cache_save=$(cat "$_ac_cf")

	t_eq "nothing is cached for it before" \
		"$(snapshots_cached_only fresh-add | count_lines)" "0"
	_ac_err=$( ( add_one "$T_ROOT/store" fresh-add ) 2>&1 >/dev/null )
	t_eq "adding it says nothing is wrong" \
		"$(printf '%s' "$_ac_err" | count_match '!!!')" "0"
	t_eq "and its table is cached the moment it is added" \
		"$(snapshots_cached_only fresh-add | count_lines)" "2"
	## which is the point: the row is filled in without opening the store again
	t_eq "so a status shows it with no note" \
		"$(cmd_status 2>&1 | count_match 'fresh-add: nothing has been read')" "0"

	printf '%s\n' "$_ac_save" >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	[ -n "$_ac_cache_save" ] && printf '%s\n' "$_ac_cache_save" >"$_ac_cf"
	return 0
}


t_test_status_footnotes() {
	printf '\nAn empty row says why, and what to do about it\n'
	_sf_save=$(cat "$T_ROOT/cache/locations.tsv")

	_sf_out=$(cmd_status 2>&1 | t_unsup)
	## the fixture's ssh location cannot be reached, and its store was never read
	t_match "an empty row points at a note" "$_sf_out" "remote .*-(1)"
	t_match "which says why there is nothing" "$_sf_out" "(1) remote: host1 is not answering"
	t_match "and what can be done about it" "$_sf_out" "ls remote"
	t_eq "a location with a table gets no note" \
		"$(printf '%s\n' "$_sf_out" | count_match 'store: nothing has been read')" "0"

	## every number in the table is answered under it, and only once
	_sf_marks=$(printf '%s\n' "$_sf_out" | sed -nE 's/.*-\(([0-9]+)\).*/\1/p' | sort -u | tr '\n' ' ')
	_sf_notes=$(printf '%s\n' "$_sf_out" | sed -nE 's/^\(([0-9]+)\) .*/\1/p' | sort -u | tr '\n' ' ')
	t_eq "every number in the table has an answer under it" "$_sf_marks" "$_sf_notes"
	t_ne "and there is at least one" "$_sf_marks" ""

	## an unattached store nobody ever read names the disk, not a scan
	t_match "an unattached store says so" "$_sf_out" "not attached and its snapshots were never listed"

	## the same store WITH a cached table keeps the plain "?" and costs no number
	printf 'awaystore\t/Volumes/NotHereAtAll\t\n' >>"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	printf 'awaystore\t2026-01-01-000000\t1767225600\taway77\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add
	_sf_out2=$(cmd_status 2>&1 | t_unsup)
	t_match "a known-but-absent store is marked, not footnoted" "$_sf_out2" "awaystore .*[0-9][0-9]*d?"
	t_eq "and gets no note of its own" \
		"$(printf '%s\n' "$_sf_out2" | count_match 'awaystore: the destination is not attached')" "0"

	## a sparsebundle that was never opened is the case this came from: the note
	## must not tell the reader to wait for a status that will never attach one
	printf 'bundle\t%s/nother.sparsebundle\t\n' "$T_ROOT" >>"$T_ROOT/cache/locations.tsv"
	mkdir -p "$T_ROOT/nother.sparsebundle"
	: >"$T_ROOT/nother.sparsebundle/Info.plist"
	locations_run_cache_drop
	_sf_out3=$(cmd_status 2>&1 | t_unsup)
	t_match "an unopened sparsebundle says a status never attaches one" \
		"$_sf_out3" "never attaches a sparsebundle"
	t_match "and names the command that reads it once" "$_sf_out3" "ls bundle"

	## An empty row must not invent a CAUSE. macado's `timemachine` row said
	## "Time Machine has not written one here" while 843G of sparsebundles sat in
	## that very folder (2026-11-03) -- the adversarial input is a store that IS
	## readable and IS empty of snapshots, where both answers look plausible.
	_sf_empty="$T_ROOT/emptystore"
	mkdir "$_sf_empty"
	t_match "a store with nothing in it says Time Machine wrote nothing here" \
		"$(status_empty_store_why "$_sf_empty")" "has not written one here"

	_sf_hold="$T_ROOT/holdsbundles"
	mkdir "$_sf_hold" "$_sf_hold/macado0.sparsebundle" "$_sf_hold/horse.sparsebundle"
	_sf_why=$(status_empty_store_why "$_sf_hold")
	t_match "a folder OF sparsebundles says so, and counts them" "$_sf_why" "holds 2 sparsebundle(s)"
	t_match "and names them" "$_sf_why" "horse.sparsebundle, macado0.sparsebundle"
	t_eq "and never claims Time Machine wrote nothing there" \
		"$(printf '%s\n' "$_sf_why" | count_match 'has not written one here')" "0"
	t_match "locally it names the bundle to register" "$_sf_why" "add $_sf_hold/<NAME>.sparsebundle"

	## the SAME folder over a share: my-tm reads a bundle where it is STORED, so
	## the command named here is the one `add` itself names when it refuses a
	## share path -- one vocabulary, not two
	_sf_mt="$T_ROOT/mount-table"
	printf '//me@ada/timeMachine on %s (smbfs, nodev, nosuid)\n' "$_sf_hold" >"$_sf_mt"
	_sf_why2=$(MOUNT_TABLE_FILE="$_sf_mt" status_empty_store_why "$_sf_hold")
	t_match "over a share it names the host it comes from" "$_sf_why2" "over a share from ada"
	t_match "and reads the bundle where it is stored" "$_sf_why2" \
		"add ada:<path on ada>/<NAME>.sparsebundle"
	rm -rf "$_sf_empty" "$_sf_hold" "$_sf_mt"

	## the `local` row's note states the CONDITION, never a cause nothing
	## established: macado is a backup CLIENT whose Time Machine was off, and the
	## note blamed "a Mac that is just a backup target" for it (2026-11-03)
	_sf_loc=$(awk '/^[\t ]*status_footnote "this Mac keeps no local snapshots/' "$T_MYTM")
	t_ne "the local row's note is there to be read" "$_sf_loc" ""
	t_match "it covers a Mac that backs nothing up" "$_sf_loc" "backs nothing up"
	t_eq "and blames being only a target for nothing" \
		"$(printf '%s\n' "$_sf_loc" | count_match 'is just a backup target')" "0"

	printf '%s\n' "$_sf_save" >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	rm -rf "$T_ROOT/nother.sparsebundle"
}


## The wait was announced as "this can take minutes over a share" -- on a local
## SATA disk, where no share is involved. What decides it is the SIZE of the
## store and the disk under it: a rotating disk seeks for every piece of APFS
## metadata in the image. Adversarial: a sparsebundle's Info.plist declares the
## capacity it may GROW to (11.4T for a 4.2T store), so an estimate taken from
## that number is ~3x wrong; only the bands that exist count.
t_test_attach_estimate() {
	printf '\nAn attach says how big the store is and how long it should take\n'
	_ae_img="$T_ROOT/est.sparsebundle"
	mkdir -p "$_ae_img/bands"
	## 8 bands x 256 MB = 2 GB real, while the plist claims 11.4 T of capacity
	{
		printf '<?xml version="1.0" encoding="UTF-8"?>\n'
		printf '<plist version="1.0"><dict>\n'
		printf '<key>band-size</key><integer>268435456</integer>\n'
		printf '<key>size</key><integer>11399877943296</integer>\n'
		printf '</dict></plist>\n'
	} >"$_ae_img/Info.plist"
	_ae_i=0
	while [ "$_ae_i" -lt 8 ]; do : >"$_ae_img/bands/$_ae_i"; _ae_i=$(( _ae_i + 1 )); done

	t_eq "the size is the bands that exist, not the capacity claimed" \
		"$(image_bytes "$_ae_img")" "2147483648"

	## the disk under it decides the rate
	_ae_save="$MOUNT_TABLE_FILE"
	MOUNT_TABLE_FILE="$T_ROOT/est.table"
	printf '/dev/disk9s1 on %s (apfs, local, journaled)\n' "$T_ROOT" >"$MOUNT_TABLE_FILE"
	printf '/dev/disk1s5 on / (apfs, local, read-only)\n' >>"$MOUNT_TABLE_FILE"
	t_eq "the image is placed on the volume it really sits on, not /" \
		"$(path_volume "$_ae_img" | cut -f1)" "$T_ROOT"

	_ae_stub="$(t_stub_dir)/diskutil"
	_ae_stub_save="$T_ROOT/diskutil.orig"
	cp "$_ae_stub" "$_ae_stub_save"
	{ printf '#!/bin/sh\n'; printf 'printf "   Solid State:              No\\n"\n'; printf 'exit 0\n'; } >"$_ae_stub"
	chmod 0755 "$_ae_stub"
	t_eq "a rotating disk is recognised" "$(image_media "$_ae_img")" "hdd"
	## 2 GB at 38 s/TB
	## a rate that makes 2 GB a visible number, rather than 4000 fake bands
	_ae_rate_save="$ATTACH_SECONDS_PER_TB_HDD"
	ATTACH_SECONDS_PER_TB_HDD=5000
	t_eq "and the estimate follows the size and that rate" \
		"$(attach_estimate "$_ae_img" | cut -f1)" "10"
	ATTACH_SECONDS_PER_TB_HDD="$_ae_rate_save"
	t_eq "the estimate says where it came from" \
		"$(attach_estimate "$_ae_img" | cut -f4)" "rate"

	{ printf '#!/bin/sh\n'; printf 'printf "   Solid State:              Yes\\n"\n'; printf 'exit 0\n'; } >"$_ae_stub"
	chmod 0755 "$_ae_stub"
	t_eq "an SSD is recognised" "$(image_media "$_ae_img")" "ssd"

	## what a real attach cost beats any rate
	attach_record "$_ae_img" 400 2147483648
	t_eq "a measured attach is preferred" \
		"$(attach_estimate "$_ae_img" | cut -f4)" "measured"
	t_eq "and its own time is what is estimated, to the second" \
		"$(attach_estimate "$_ae_img" | cut -f1)" "400"
	## a store that has grown since scales that measurement
	attach_record "$_ae_img" 400 1073741824
	t_eq "a store twice the size it was doubles the estimate" \
		"$(attach_estimate "$_ae_img" | cut -f1)" "800"
	rm -f "$(attach_record_file "$_ae_img")"

	## a bundle with no bands yet has nothing to estimate from, and says nothing
	_ae_empty="$T_ROOT/empty.sparsebundle"; mkdir -p "$_ae_empty/bands"
	cp "$_ae_img/Info.plist" "$_ae_empty/Info.plist"
	t_eq "an image with no bands yields no estimate" \
		"$(attach_estimate "$_ae_empty" >/dev/null 2>&1 && echo guessed || echo silent)" "silent"

	t_eq "seconds are written for people" "$(human_secs 157) $(human_secs 45) $(human_secs 5400)" "2m37s 45s 1h30m"

	cp "$_ae_stub_save" "$_ae_stub"; chmod 0755 "$_ae_stub"
	MOUNT_TABLE_FILE="$_ae_save"
	rm -rf "$_ae_img" "$_ae_empty" "$_ae_stub_save"
}

## The attach message named a share that is not involved: every store my-tm
## attaches is on this Mac, because one on a share is refused where it is
## registered and read over ssh instead.
t_test_attach_message_is_about_this_disk() {
	printf '\nThe attach message describes the disk it is really on\n'
	t_eq "no message promises a share any more" \
		"$(awk '/^[\t ]*msg "attaching/ && /over a share/ {n++} END {print n + 0}' "$T_MYTM")" "0"
	t_eq "and neither does --help" "$(usage | count_match 'over a share')" "0"
}

## REGRESSION: hdiutil keeps attaching after the run that started it is gone.
## Every interrupted run left one behind -- six were found queued on one store,
## competing for the same image so that none of them finished, and the one that
## eventually did left the image attached with nothing recorded to release it.
t_test_attach_is_not_orphaned() {
	printf '\nAn attach does not outlive the run that started it\n'
	## written from HERE, not read through $(...): a subshell resets the traps
	trap >"$T_ROOT/traps.out"
	t_match "a dropped connection is trapped, not just Ctrl-C" \
		"$(cat "$T_ROOT/traps.out")" "HUP"
	rm -f "$T_ROOT/traps.out"

	## the pidfile is what lets the run's cleanup reach a child of a subshell
	sleep 30 &
	_atn_p=$!
	printf '%s\n' "$_atn_p" >"$ATTACH_PIDFILE"
	cleanup_attach
	t_eq "cleanup stops an attach that is still running" \
		"$(kill -0 "$_atn_p" 2>/dev/null && echo alive || echo stopped)" "stopped"
	t_eq "and forgets it" "$([ -f "$ATTACH_PIDFILE" ] && echo left || echo gone)" "gone"
	wait "$_atn_p" 2>/dev/null

	## a pid that has already exited is not an error, and nothing is killed
	( exit 0 ) & _atn_d=$!
	wait "$_atn_d" 2>/dev/null
	printf '%s\n' "$_atn_d" >"$ATTACH_PIDFILE"
	cleanup_attach
	t_eq "a pid that is already gone is no error" "$?" "0"
	rm -f "$ATTACH_PIDFILE"

	## and the real shape: the run dies mid-attach, its cleanup kills the child
	_atn_img="$T_ROOT/orphan.sparsebundle"; mkdir -p "$_atn_img"
	_atn_stub="$(t_stub_dir)/hdiutil"
	{
		printf '#!/bin/sh\n'
		# shellcheck disable=SC2016  # writing a script: $1 is the STUB's argument
		printf 'if [ "$1" = "info" ]; then exit 0; fi\n'
		printf 'sleep 60\n'
		printf 'exit 0\n'
	} >"$_atn_stub"
	chmod 0755 "$_atn_stub"
	( image_attach "$_atn_img" >/dev/null 2>&1 ) &
	_atn_run=$!
	_atn_i=0
	while [ ! -f "$ATTACH_PIDFILE" ] && [ "$_atn_i" -lt 40 ]; do
		_atn_i=$(( _atn_i + 1 )); sleep 0.25
	done
	_atn_child=$(cat "$ATTACH_PIDFILE" 2>/dev/null)
	t_ne "the attach in flight is recorded" "$_atn_child" ""
	kill "$_atn_run" 2>/dev/null; wait "$_atn_run" 2>/dev/null
	cleanup_attach
	t_eq "killing the run leaves no attach behind" \
		"$(kill -0 "$_atn_child" 2>/dev/null && echo alive || echo stopped)" "stopped"
	## ...and no lock behind either: the next run must not wait on a dead owner
	## and then announce it is breaking a lock, when the "interrupted run" was
	## the reader's own Ctrl-C a second earlier
	t_eq "and hands its attach lock back" \
		"$([ -d "$MOUNT_ROOT/.attaching.$(slug "$_atn_img")" ] && echo held || echo released)" "released"
	rm -rf "$_atn_img"; rm -f "$ATTACH_PIDFILE"
	attach_unlock "$MOUNT_ROOT/.attaching.$(slug "$_atn_img")"

	## adversarial: a record pointing at a lock ANOTHER live run holds must not
	## release it -- that run is still attaching
	_atn_lk="$MOUNT_ROOT/.attaching.someone-else"
	mkdir -p "$_atn_lk"
	sleep 30 &
	_atn_other=$!
	printf '%s\n' "$_atn_other" >"$_atn_lk/owner"
	printf '%s\n' "$_atn_lk" >"$ATTACH_LOCKFILE"
	cleanup_attach
	t_eq "another run's lock is left to that run" \
		"$([ -d "$_atn_lk" ] && echo held || echo released)" "held"
	kill "$_atn_other" 2>/dev/null; wait "$_atn_other" 2>/dev/null
	rm -f "$_atn_lk/owner"; rmdir "$_atn_lk" 2>/dev/null
	rm -f "$_atn_stub"
}

## Two runs asking for the same image at once started two attaches of it, which
## then competed and took longer than either alone. The second must wait for
## the first and use its result.
## A status on another Mac asks it for `-J --cached ls <path>`, and the JSON
## table read it LIVE: on ada that attached the sparsebundle -- minutes of wait
## for a line that must be instant, the very cost --cached exists to avoid.
## Adversarial: the cache is made STALE, so anything but --cached does attach --
## which is the control, and without it the check would pass on a fresh cache.
t_test_json_cached_opens_nothing() {
	printf '\nThe JSON table honours --cached: it opens nothing\n'
	_jc_save=$(cat "$T_ROOT/cache/locations.tsv")
	_jc_img="$T_ROOT/jcached.sparsebundle"; mkdir "$_jc_img"; : >"$_jc_img/Info.plist"
	printf 'jcimg\t%s\t\n' "$_jc_img" >>"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	printf 'jcimg\t2025-01-01-000000\t1735689600\tjc0001\t-\t-\t-\t-\t-\tok\tData\n' | t_cache_add
	## an hdiutil that RECORDS an attach (and fails it); the suite has none of
	## its own, so this one is removed again at the end
	_jc_h="$(t_stub_dir)/hdiutil"
	{ printf '#!/bin/sh\n'; printf 'printf "hdiutil %%s\\n" "$*" >>"%s"\n' "$(t_calls)"; printf 'exit 1\n'; } >"$_jc_h"
	chmod 0755 "$_jc_h"
	touch -t 202001010000 "$(snapshots_cache_file)"
	: >"$(t_calls)"
	_jc_out=$( ( JSON=1; OPT_CACHED=0; cmd_ls jcimg ) 2>&1 )
	t_ne "(without --cached the stale table IS read live: it attaches)" \
		"$(grep -c 'hdiutil attach' "$(t_calls)")" "0"
	touch -t 202001010000 "$(snapshots_cache_file)"
	: >"$(t_calls)"
	_jc_out=$( ( JSON=1; OPT_CACHED=1; cmd_ls jcimg ) 2>&1 )
	t_eq "with --cached it attaches nothing" "$(grep -c 'hdiutil attach' "$(t_calls)")" "0"
	t_match "and still answers from the cache" "$_jc_out" '"snapshot": "2025-01-01-000000"'
	t_match "(saying the table is a cached one)" "$_jc_out" '"from_cache": true'
	rm -f "$_jc_h"
	printf '%s\n' "$_jc_save" >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	rm -rf "$_jc_img"
}

## The attach lock broke an OWNER-LESS lock on sight, and that is exactly how a
## holder looks in the moment between mkdir and writing its pid: two runs then
## broke each other's lock in a tight loop, for ever (ada, 2026-10-26: several
## my-tm at full CPU, a status that never returned). Adversarial: the lock is
## left owner-less and the grace is LONGER than the wait -- the run must wait
## and give up, never take it over; and a LIVE owner is never taken over either.
t_test_attach_lock_waits_for_an_owner() {
	printf '\nAn owner-less attach lock is waited for, not broken\n'
	_lw_img="$T_ROOT/lockwait.sparsebundle"; rm -rf "$_lw_img"; mkdir "$_lw_img"
	: >"$_lw_img/Info.plist"
	need_dir "$MOUNT_ROOT" >/dev/null 2>&1
	_lw_lock="$MOUNT_ROOT/.attaching.$(slug "$_lw_img")"
	rm -rf "$_lw_lock"; mkdir "$_lw_lock"             # a lock with no owner yet
	_lw_out=$( ( ATTACH_LOCK_ORPHAN="60s"; ATTACH_LOCK_MAX_WAIT="2s"; ATTACH_POLL="1s"
	             image_attach "$_lw_img" ) 2>&1 )
	t_eq "it is NOT taken over while the grace lasts" \
		"$(printf '%s\n' "$_lw_out" | count_match 'taking it over')" "0"
	t_match "it waits, then says it waited too long" "$_lw_out" "waited .* and it never finished"
	t_eq "(and the lock is left for its owner)" "$([ -d "$_lw_lock" ] && echo kept || echo gone)" "kept"
	## ...and a lock that STAYS owner-less is taken over, once the grace is over
	_lw_out2=$( ( ATTACH_LOCK_ORPHAN="3s"; ATTACH_LOCK_MAX_WAIT="30s"; ATTACH_POLL="1s"
	             image_attach "$_lw_img" ) 2>&1 )
	## the number is the counter, one ATTACH_POLL per look: 3 one-second steps
	## reach 3s exactly, where two-second steps would report 4s
	t_match "a lock that stays owner-less is taken over, out loud" "$_lw_out2" \
		"has had no owner for 3s -- taking it over"
	## a LIVE owner is waited for, whatever the grace
	rm -rf "$_lw_lock"; mkdir "$_lw_lock"; printf '%s\n' "$$" >"$_lw_lock/owner"
	_lw_out3=$( ( ATTACH_LOCK_ORPHAN="2s"; ATTACH_LOCK_MAX_WAIT="2s"; ATTACH_POLL="1s"
	             image_attach "$_lw_img" ) 2>&1 )
	t_eq "a live owner's lock is never taken over" \
		"$(printf '%s\n' "$_lw_out3" | count_match 'taking it over')" "0"
	t_match "(it waits for it and gives up in the end)" "$_lw_out3" "waited .* and it never finished"
	rm -rf "$_lw_lock" "$_lw_img"
}

t_test_attach_one_at_a_time() {
	printf '\nOne attach at a time per image\n'
	## the handshake is what is tested, not the clock: a 1s poll and a stub
	## that attaches for 3s show it as well as the defaults do, in a fifth
	## of the time
	_aol_img="$T_ROOT/shared.sparsebundle"; mkdir -p "$_aol_img"
	_aol_n="$T_ROOT/attach.count"; : >"$_aol_n"
	_aol_done="$T_ROOT/attach.done"; rm -f "$_aol_done"
	_aol_stub="$(t_stub_dir)/hdiutil"
	## records every attach, and answers "info" as attached once one finished
	{
		printf '#!/bin/sh\n'
		# shellcheck disable=SC2016  # writing a script: the stub reads its own args
		printf 'if [ "$1" = "info" ]; then\n'
		printf '  [ -f "%s" ] || exit 0\n' "$_aol_done"
		printf '  %s\n' 'cat <<XEOF'
		printf '<?xml version="1.0" encoding="UTF-8"?>\n'
		printf '<plist version="1.0"><dict><key>images</key><array><dict>\n'
		printf '<key>image-path</key><string>%s</string>\n' "$_aol_img"
		printf '<key>system-entities</key><array><dict>\n'
		printf '<key>mount-point</key><string>/Volumes/Shared</string>\n'
		printf '</dict></array></dict></array></dict></plist>\n'
		printf 'XEOF\n'
		printf '  exit 0\n'
		printf 'fi\n'
		printf 'printf "attach\\n" >>"%s"\n' "$_aol_n"
		printf 'sleep 3\n'
		printf 'touch "%s"\n' "$_aol_done"
		printf '%s\n' 'cat <<XEOF'
		printf '<?xml version="1.0" encoding="UTF-8"?>\n'
		printf '<plist version="1.0"><dict><key>system-entities</key><array><dict>\n'
		printf '<key>mount-point</key><string>/Volumes/Shared</string>\n'
		printf '</dict></array></dict></plist>\n'
		printf 'XEOF\n'
		printf 'exit 0\n'
	} >"$_aol_stub"
	chmod 0755 "$_aol_stub"

	_aol_lock="$MOUNT_ROOT/.attaching.$(slug "$_aol_img")"
	attach_unlock "$_aol_lock"
	( ATTACH_QUIET="1s"; ATTACH_POLL="1s"
	  image_attach "$_aol_img" ) >"$T_ROOT/attach.first" 2>/dev/null &
	_aol_run=$!
	_aol_i=0
	while [ ! -d "$_aol_lock" ] && [ "$_aol_i" -lt 40 ]; do
		_aol_i=$(( _aol_i + 1 )); sleep 0.25
	done
	_aol_second=$( ( ATTACH_QUIET="1s"; ATTACH_POLL="1s"
	                 image_attach "$_aol_img" ) 2>"$T_ROOT/attach.second.err")
	wait "$_aol_run" 2>/dev/null
	t_eq "hdiutil was asked to attach it once, not twice" \
		"$(count_lines < "$_aol_n")" "1"
	t_eq "the waiting run gets the same mountpoint" "$_aol_second" "/Volumes/Shared"
	t_eq "the first run gets it too" "$(cat "$T_ROOT/attach.first")" "/Volumes/Shared"
	t_match "and says what it is waiting for" \
		"$(cat "$T_ROOT/attach.second.err")" "attached by another run"

	## a lock left by a run that died is taken over, and said so
	mkdir -p "$_aol_lock"; printf '999999\n' >"$_aol_lock/owner"
	rm -f "$_aol_done"; : >"$_aol_n"
	_aol_third=$( ( ATTACH_QUIET="1s"; ATTACH_POLL="1s"
	                image_attach "$_aol_img" ) 2>"$T_ROOT/attach.third.err")
	t_match "a lock whose owner is gone is taken over, out loud" \
		"$(cat "$T_ROOT/attach.third.err")" "interrupted run left the attach lock"
	t_eq "and the attach then happens" "$_aol_third" "/Volumes/Shared"
	attach_unlock "$_aol_lock"
	rm -rf "$_aol_img"; rm -f "$_aol_n" "$_aol_done" "$_aol_stub"
}

## The remote does the slow work -- attaching a sparsebundle takes minutes --
## and its progress was sent to /dev/null, so the caller saw a silent hang.
## Its ssh also had no BatchMode or timeout, so it could wait for a password
## nobody would ever type, while the discovery call beside it had both.
t_test_remote_progress_reaches_the_caller() {
	printf '\nThe remote says what it is doing, and its ssh is bounded\n'
	_rpt_stub="$(t_stub_dir)/ssh"
	{
		printf '#!/bin/sh\n'
		printf 'printf "ssh %%s\\n" "$*" >>"%s"\n' "$(t_calls)"
		printf '%s\n' 'printf " >>> attaching horse.sparsebundle -- this can take minutes over a share\n" >&2'
		printf '%s\n' 'printf "    > still attaching, 22s so far\n" >&2'
		printf '%s\n' 'printf " !!! something the remote warns about\n" >&2'
		printf '%s\n' 'printf "[\n"'
		printf '%s\n' 'printf "  {\"location\": \"path-x\", \"snapshot\": \"2026-01-02-030405\"}\n"'
		printf '%s\n' 'printf "]\n"'
		printf 'exit 0\n'
	} >"$_rpt_stub"
	chmod 0755 "$_rpt_stub"
	: >"$(t_calls)"

	_rpt_names=$(remote_snap_names remote 2>"$T_ROOT/remote.err")
	t_eq "the snapshot list still comes back" "$_rpt_names" "2026-01-02-030405"
	t_match "the remote's progress reaches the screen" \
		"$(cat "$T_ROOT/remote.err")" "this can take minutes"
	t_match "named for the host that is doing it" \
		"$(cat "$T_ROOT/remote.err")" "host1: attaching"
	t_match "a warning stays a warning" \
		"$(cat "$T_ROOT/remote.err")" "!!! host1: something the remote warns"
	t_eq "and nothing of it leaks into the answer" \
		"$(printf '%s' "$_rpt_names" | count_match 'attaching')" "0"

	t_eq "the ssh never waits for a password" \
		"$(count_match 'BatchMode=yes' < "$(t_calls)")" "1"
	t_eq "and gives up on a host that cannot answer" \
		"$(count_match 'ConnectTimeout' < "$(t_calls)")" "1"

	## put the suite's own stub back
	cat >"$_rpt_stub" <<_EOF
#!/bin/sh
printf 'ssh %s\n' "\$*" >>"$(t_calls)"
exit 255
_EOF
	chmod 0755 "$_rpt_stub"
}

## REGRESSION: a my-tm that looped on ada held a status on horse with it for as
## long as it was left alone. ConnectTimeout bounds the CONNECTION, and the
## connection was healthy throughout -- so the RUN needs a bound of its own.
t_test_remote_command_is_bounded() {
	printf '\nA remote command that never answers is given up on\n'
	_rb_stub="$(t_stub_dir)/ssh"; cp "$_rb_stub" "$T_ROOT/ssh.rb"
	_rb_save="$SSH_RUN_TIMEOUT"; SSH_RUN_TIMEOUT="1s"

	## A far side that answers nothing, ever. `exec`, so the stub IS the sleep:
	## a real ssh has no local child, and a stub that left one would hold the
	## caller's pipe open past the kill -- its own artefact, not my-tm's doing.
	{ printf '#!/bin/sh\n'; printf 'exec sleep 30\n'; } >"$_rb_stub"
	chmod 0755 "$_rb_stub"
	_rb_t0=$(now_epoch)
	_rb_err=$( ( remote_run remote ls /x ) 2>&1 >/dev/null ) && _rb_rc=0 || _rb_rc=1
	_rb_el=$(( $(now_epoch) - _rb_t0 ))
	t_eq "it gives up instead of waiting with it" \
		"$([ "$_rb_el" -le 8 ] && echo bounded || echo "waited ${_rb_el}s")" "bounded"
	t_eq "and reports a failure, not a silent success" "$_rb_rc" "1"
	t_match "naming the host and the bound" "$_rb_err" "host1 did not answer in 1s"

	## ...while a JOB has none: an index walk on the far side is hours, and
	## killing one for being slow is worse than waiting for it
	{ printf '#!/bin/sh\n'; printf 'exec sleep 3\n'; } >"$_rb_stub"
	chmod 0755 "$_rb_stub"
	_rb_jerr=$( ( remote_job remote index /x ) 2>&1 >/dev/null ) && _rb_jrc=0 || _rb_jrc=1
	t_eq "a job outlives the bound" "$_rb_jrc" "0"
	t_eq "and nothing is said about giving up" \
		"$(printf '%s\n' "$_rb_jerr" | count_match 'did not answer')" "0"

	## and a host that answers pays nothing for the watchdog: it must not hold
	## the caller's pipe open, which is the very hang it exists to prevent
	SSH_RUN_TIMEOUT="30s"
	{ printf '#!/bin/sh\n'; printf 'printf "answer\\n"\n'; } >"$_rb_stub"
	chmod 0755 "$_rb_stub"
	_rb_t0=$(now_epoch)
	_rb_out=$(remote_run remote ls /x 2>/dev/null)
	_rb_el=$(( $(now_epoch) - _rb_t0 ))
	t_eq "the answer comes back at once, not when the bound is over" \
		"$([ "$_rb_el" -le 3 ] && echo prompt || echo "waited ${_rb_el}s")" "prompt"
	t_eq "(and it is the answer)" "$_rb_out" "answer"

	SSH_RUN_TIMEOUT="$_rb_save"
	cp "$T_ROOT/ssh.rb" "$_rb_stub"; chmod 0755 "$_rb_stub"; rm -f "$T_ROOT/ssh.rb"
}

## REGRESSION: the design promised an "exclusive size" column from tmutil
## uniquesize. That tool refuses on an APFS Time Machine store
## ("pathInAPFSBackup"), and nothing else on macOS reports per-snapshot space,
## so the column could never be filled -- while index paid for a second full
## walk of every snapshot to ask.
t_test_no_exclusive_size_claims() {
	printf '\nNo column claims a number macOS will not give\n'
	t_eq "ls has no UNIQUE column" \
		"$(cmd_ls store 2>&1 | count_match 'UNIQUE')" "0"
	t_eq "--help offers no --unique" "$(usage | count_match '--unique')" "0"
	t_match "and says why there is no such column" "$(usage)" "no per-snapshot exclusive size"
	: >"$(t_calls)"
	_rows=$(snapshots_get store)
	_ts=$(printf '%s\n' "$_rows" | head -n 1 | awk -F'\t' '{print $2}')
	index_one store "$_ts" >/dev/null 2>&1
	t_eq "index never calls uniquesize" \
		"$(count_match 'tmutil uniquesize' < "$(t_calls)")" "0"
}

## The site file: its values when it is there, the neutral ones when it is
## not -- an exported variable never in their place -- an error when it is
## there but unreadable. Adversarial: the directories are asserted from the
## DEFAULTS block and the --create-config text as they really run, after the
## site file, so a default left on a literal path fails here; the search reads
## the site's directory first, the shared .GLOBAL before the host's file; and
## the defaults --install writes never land in the offer directory every
## machine shares.
t_test_site_conf_gives_the_bases_the_search_and_the_offer() {
	printf '\nThe site file gives the bases, the search and the offer\n'
	_sc_save="$SITE_CONF"; _sc_home="$HOME"
	SITE_CONF="$T_ROOT/sc-site.conf"; rm -f "$SITE_CONF"
	t_eq "without the file: the neutral values, an exported one ignored" \
		"$( (DATA_BASE_DIR=/elsewhere; export DATA_BASE_DIR; read_site
		    printf '%s|%s|%s|%s' "$DATA_BASE_DIR" "$LOG_BASE_DIR" "$CONFIG_SEARCH_DIR" "$CONFIG_OFFER_DIR") 2>&1)" \
		"/var/db|/var/log||"

	_sc_f="$T_ROOT/sc-farm"; _sc_g="$T_ROOT/sc-global"; HOME="$T_ROOT/sc-home"
	mkdir "$_sc_f" "$HOME"
	printf '%s\n' 'DATA_BASE_DIR="/srv/data"' 'LOG_BASE_DIR="/srv/log"' "CONFIG_SEARCH_DIR=\"$_sc_f\"" \
		"CONFIG_OFFER_DIR=\"$_sc_g\"" 'CONFIG_OFFER_NOTE="linked there by a run"' >"$SITE_CONF"
	_sc_u=$(id -un)
	_sc_want="/srv/data/my-tm|/srv/data/$_sc_u/my-tm|/srv/log/$_sc_u/my-tm|/srv/data/my-tm/mount|/srv/data/my-tm/no-eject|/srv/data/my-tm/backup.lock|/srv/data/my-tm/last-backup"
	# shellcheck disable=SC2016  # evaluated later, in the subshell that sets them
	_sc_dirs='printf "%s|%s|%s|%s|%s|%s|%s" "$CACHE_DIR" "$CACHE_DIR_USER" "$LOG_DIR" "$MOUNT_ROOT" "$NO_EJECT_FLAGFILE" "$LOCKFILE" "$LAST_BACKUP_RECORD"'
	t_eq "the built-in directories hang off the site's bases" \
		"$( (read_site; eval "$(awk '/^## DEFAULTS -- all neutral/ {d = 1; next}
		                              /^## RUNTIME STATE \(never in the config\)/ {d = 0} d' "$T_MYTM")"
		     eval "$_sc_dirs") 2>&1)" "$_sc_want"
	t_eq "and so do the ones --create-config writes" \
		"$( (read_site; eval "$(cmd_create_config)"; eval "$_sc_dirs") 2>&1)" "$_sc_want"

	read_site
	printf 'CACHE_TTL=1111\nID_LEN=7\n' >"$_sc_f/my-tm.conf.GLOBAL"
	printf 'CACHE_TTL=4242\n' >"$_sc_f/my-tm.conf"
	t_eq "the site's search directory is read: the shared file first, then the host's" \
		"$(config_search_first | tr '\n' ' ')" "$_sc_f/my-tm.conf.GLOBAL $_sc_f/my-tm.conf "
	t_eq "--install's defaults go where a plain run looks, not to the shared offer directory" \
		"$(config_bootstrap_path)" "/etc/my-tm.conf"

	chmod 000 "$SITE_CONF"
	_sc_o=$( (read_site) 2>&1); _sc_rc=$?
	chmod 600 "$SITE_CONF"
	t_eq "there but unreadable: an error, not the neutral values" \
		"$_sc_rc $(printf '%s\n' "$_sc_o" | count_match "cannot read $SITE_CONF")" "1 1"

	rm -rf "$_sc_f" "$HOME" "$SITE_CONF"
	SITE_CONF="$_sc_save"; HOME="$_sc_home"; read_site
}

## The site file behind a folder this user cannot search, or a link to
## nothing: read_site cannot tell whether it is there -- an error, never the
## neutral values ([ -e ] says "no" for both); plainly absent, the neutral ones.
t_test_site_conf_unsearchable_is_an_error() {
	printf '\nThe site file behind a closed folder, or a link to nothing, is an error\n'
	_su_save="$SITE_CONF"
	mkdir "$T_ROOT/su-closed"
	printf 'DATA_BASE_DIR="/srv/data"\n' >"$T_ROOT/su-closed/site.conf"
	chmod 000 "$T_ROOT/su-closed"
	ln -s "$T_ROOT/su-nowhere.conf" "$T_ROOT/su-dangling.conf"
	for _su_c in "$T_ROOT/su-closed/site.conf" "$T_ROOT/su-dangling.conf"; do
		SITE_CONF="$_su_c"
		_su_o=$( (read_site) 2>&1); _su_rc=$?
		t_eq "${_su_c##*/su-}: an error naming the file, not the neutral values" \
			"$_su_rc $(printf '%s\n' "$_su_o" | count_match "cannot tell whether $_su_c is there")" "1 1"
	done
	chmod 700 "$T_ROOT/su-closed"
	SITE_CONF="$T_ROOT/su-absent.conf"
	t_eq "plainly absent: the neutral values" \
		"$( (read_site; printf '%s|%s' "$LOG_BASE_DIR" "$CONFIG_SEARCH_DIR") 2>&1)" "/var/log|"
	rm -rf "$T_ROOT/su-closed" "$T_ROOT/su-dangling.conf"
	SITE_CONF="$_su_save"; read_site
}

## REGRESSION: a store that is not attached answered -J with an empty array and
## made every <ID> in it unresolvable, so rm/show/mount all said "no such
## snapshot" about backups my-tm had listed a moment earlier. The last known
## table is the honest answer, and one place decides it for every caller.
t_test_detached_store_still_answers() {
	printf '\nA detached store answers from its last known table\n'
	_cf=$(snapshots_cache_file)
	printf 'gonestore\t/Volumes/NotHere\t\n' >>"$T_ROOT/cache/locations.tsv"
	printf 'gonestore\t2026-08-20-155805\t1755698285\tzz9999\t-\t1\t2\t3\t-\tok\tData\n' | t_cache_add

	t_eq "snapshots_get falls back to the cache" \
		"$(snapshots_get gonestore | count_lines)" "1"
	t_match "an ID in it still resolves" "$(resolve_id zz9999 2>/dev/null)" "gonestore"
	_j=$(JSON=1 cmd_ls gonestore 2>/dev/null)
	t_match "-J reports the snapshot" "$_j" "2026-08-20-155805"
	t_match "and flags that it came from cache" "$_j" '"from_cache": true'

	grep -v '^gonestore' "$T_ROOT/cache/locations.tsv" >"$T_ROOT/l.tmp" && mv "$T_ROOT/l.tmp" "$T_ROOT/cache/locations.tsv"
	cache_read_checked "$_cf" 2>/dev/null | grep -v '^gonestore' | cache_write_checked "$_cf"
}

## REGRESSION: rm verifies against the store before deleting. When the store
## was not attached that check found nothing and reported "already deleted" --
## a deletion that never happened, about a backup that is very likely still
## there. Unverifiable is its own answer.
t_test_rm_needs_the_store() {
	printf '\nrm will not guess about a store it cannot see\n'
	_cf=$(snapshots_cache_file)
	printf 'gonestore\t/Volumes/NotHere\t\n' >>"$T_ROOT/cache/locations.tsv"
	printf 'gonestore\t2026-08-20-155805\t1755698285\tzz9999\t-\t1\t2\t3\t-\tok\tData\n' | t_cache_add
	: >"$(t_calls)"
	_out=$( ( cmd_rm zz9999 ) 2>&1 )
	t_match "it says it cannot verify" "$_out" "cannot verify"
	t_eq "it does not claim the snapshot is already deleted" \
		"$(printf '%s\n' "$_out" | count_match 'already deleted')" "0"
	t_eq "and nothing was run" "$(count_match 'tmutil delete' < "$(t_calls)")" "0"
	grep -v '^gonestore' "$T_ROOT/cache/locations.tsv" >"$T_ROOT/l.tmp" && mv "$T_ROOT/l.tmp" "$T_ROOT/cache/locations.tsv"
	cache_read_checked "$_cf" 2>/dev/null | grep -v '^gonestore' | cache_write_checked "$_cf"
}

## REGRESSION: snap_mount and image_attach are called inside $(...) to capture
## the path they return. Their progress lines went to stdout, so under -V the
## captured "path" was the echo plus the path -- every mountpoint my-tm handled
## was corrupted, and only in verbose mode.
t_test_progress_goes_to_stderr() {
	printf '\nProgress never contaminates a captured value\n'
	_old="$VRB"; VRB=1
	_v=$( { run_traced true one two; printf 'THEVALUE\n'; } 2>/dev/null )
	t_eq "run_traced's echo stays out of the value" "$_v" "THEVALUE"
	_v=$( { why "an explanation"; printf 'THEVALUE\n'; } 2>/dev/null )
	t_eq "why stays out of the value" "$_v" "THEVALUE"
	_v=$( { msg "a milestone"; printf 'THEVALUE\n'; } 2>/dev/null )
	t_eq "msg stays out of the value" "$_v" "THEVALUE"
	## and they are still visible on stderr
	_e=$( { run_traced true marker; } 2>&1 >/dev/null )
	t_match "but they are still shown" "$_e" "marker"
	VRB="$_old"
}

## Usage sampling is driven by backup EVENTS, and the trend it feeds must not
## extrapolate from a series too short to mean anything.
t_test_usage_trend() {
	printf '\nStore growth and capacity\n'
	_f="$(cache_write_dir)/usage.trendtest.tsv"
	need_dir "$(dirname "$_f")"

	## a single sample says nothing
	printf '1000000\t1000\t5000\t10\t2026-08-01-000000\n' >"$_f"
	t_eq "one sample yields no trend" \
		"$(usage_trend trendtest >/dev/null 2>&1 && echo yes || echo no)" "no"

	## two samples an hour apart is still too short to extrapolate from
	printf '1003600\t2000\t4000\t11\t2026-08-01-010000\n' >>"$_f"
	t_eq "too short a span yields no trend" \
		"$(usage_trend trendtest >/dev/null 2>&1 && echo yes || echo no)" "no"

	## ten days, growing 100 bytes/day, 1000 free -> 10 days left
	## (written in one go: redirecting INTO a file you are also reading
	## truncates it before the read happens)
	{
		printf '1000000\t1000\t2000\t10\t2026-08-01-000000\n'
		printf '1864000\t2000\t1000\t20\t2026-08-10-000000\n'
	} >"$_f"
	_tr=$(usage_trend trendtest)
	t_eq "growth per day"  "$(printf '%s' "$_tr" | cut -f1)" "100"
	t_eq "free space"      "$(printf '%s' "$_tr" | cut -f2)" "1000"
	t_eq "days remaining"  "$(printf '%s' "$_tr" | cut -f3)" "10"

	## a store that thins as fast as it grows must not claim a doomsday
	printf '1000000\t5000\t1000\t10\t2026-08-01-000000\n1864000\t4000\t2000\t9\t2026-08-10-000000\n' >"$_f"
	_tr=$(usage_trend trendtest)
	t_eq "shrinking gives no forecast" "$(printf '%s' "$_tr" | cut -f3)" "-1"

	## REGRESSION (macado, 2026-11-30): usage.timemachine.tsv mixed rows from the
	## 16T smb share (11.3T used) and the 5.5T bundle volume (0.88T used), so
	## usage_trend read the volume switch as 26.6d of "not growing"
	{
		printf '1793742996\t11331116662784\t4669440000000\t38\t2026-11-03-195636\n'
		printf '1796041236\t11331116662784\t4669440000000\t39\t2026-11-30-122036\n'
		printf '1796042000\t881838960640\t4587519995904\t40\t2026-11-30-134324\n'
	} >"$_f"
	t_eq "volume switch with one new sample yields no trend" \
		"$(usage_trend trendtest >/dev/null 2>&1 && echo yes || echo no)" "no"

	## once the new volume has its own span, the trend covers only the new series
	{
		printf '1793742996\t11331116662784\t4669440000000\t38\t2026-11-03-195636\n'
		printf '1796041236\t11331116662784\t4669440000000\t39\t2026-11-30-122036\n'
		printf '1796042000\t881838960640\t4587519995904\t40\t2026-11-30-134324\n'
		printf '1796128400\t891838960640\t4577519995904\t41\t2026-12-01-134324\n'
	} >"$_f"
	_tr=$(usage_trend trendtest)
	t_eq "after switch, growth is measured on new volume" "$(printf '%s' "$_tr" | cut -f1)" "10000000000"
	t_eq "after switch, span counts only new volume"     "$(printf '%s' "$_tr" | cut -f4)" "1.0"
	t_eq "after switch, samples count only new volume"  "$(printf '%s' "$_tr" | cut -f5)" "2"
	rm -f "$_f"
}

## REGRESSION: snapshots get thinned and purged, but the index went on claiming
## to cover them. Their deltas cannot merely be deleted either: a delta records
## changes against the PREVIOUS walk, so dropping one from the middle makes
## every later snapshot inherit the version before it.
t_test_version_store_pruning() {
	printf '\nPruning snapshots that no longer exist\n'
	_d=$(vs_dir store)
	need_dir "$_d"
	_cov=$(index_covered_file store)
	need_dir "$(dirname "$_cov")"

	## the fixture store really has these two; the third is invented
	_live=$(snap_names store | LC_ALL=C sort)
	_a=$(printf '%s\n' "$_live" | head -n 1)
	_b=$(printf '%s\n' "$_live" | tail -n 1)
	_gone=2020-01-01-000000
	printf '%s\n%s\n%s\n' "$_a" "$_gone" "$_b" >"$_cov"

	## the purged snapshot changed two files; the next one changed one of them
	printf '/keep/only-in-old\t11\t111\n/both/changed\t22\t222\n' | gzip -c >"$_d/d.$_gone.tsv.gz"
	printf '/both/changed\t99\t999\n' | gzip -c >"$_d/d.$_b.tsv.gz"

	vs_prune store >/dev/null 2>&1
	_sq=$(gzip -cd <"$_d/d.$_b.tsv.gz" 2>/dev/null)

	t_eq "the purged snapshot is no longer claimed as covered" \
		"$(count_match "$_gone" < "$_cov")" "0"
	t_eq "the ones that exist still are" "$(count_lines < "$_cov")" "2"
	t_eq "its delta file is gone" \
		"$([ -f "$_d/d.$_gone.tsv.gz" ] && echo left || echo gone)" "gone"
	## the squash: what only the old delta knew must survive in the next one...
	t_eq "a row only the purged delta had is carried forward" \
		"$(printf '%s\n' "$_sq" | awk -F'\t' '$1 == "/keep/only-in-old" {print $2}')" "11"
	## ...and where both knew a path, the LATER one must win
	t_eq "the later version wins for a path both changed" \
		"$(printf '%s\n' "$_sq" | awk -F'\t' '$1 == "/both/changed" {print $2}')" "99"
	t_eq "and it is not duplicated" \
		"$(printf '%s\n' "$_sq" | count_match '/both/changed')" "1"
	rm -rf "$_d" "$_cov"
}

## REGRESSION: the health table documented a Full Disk Access check that did
## not exist. Without it, tmutil delete and verifychecksums fail one by one
## with their own errors instead of one pointer at the cause.
t_test_full_disk_access() {
	printf '\nFull Disk Access\n'
	_saved="$FDA_PROBE"

	_ok="$T_ROOT/fda_ok"; printf 'x\n' >"$_ok"
	FDA_PROBE="$_ok"
	t_true has_full_disk_access

	## TCC denies the read, so the probe must READ, not merely stat
	_no="$T_ROOT/fda_denied"; printf 'x\n' >"$_no"; chmod 000 "$_no"
	FDA_PROBE="$_no"
	t_eq "an unreadable probe is detected" \
		"$(has_full_disk_access && echo granted || echo denied)" "denied"
	t_match "and health says so with a pointer" "$(cmd_health 2>&1)" "Full Disk Access"
	t_match "naming where to grant it" "$(cmd_health 2>&1)" "System Settings"

	## a probe that is not there at all must not raise a false alarm
	FDA_PROBE="$T_ROOT/does-not-exist"
	t_true has_full_disk_access

	chmod 644 "$_no" 2>/dev/null
	FDA_PROBE="$_saved"
}

## A sparsebundle records the UUID of the Mac it backs up. That makes "is this
## my own backup history?" a fact rather than a guess -- which is what lets
## my-tm pick up its own bundles automatically while leaving other machines'
## backups alone.
## A sparsebundle belongs to the machine that STORES it. Adversarial: detection
## picked up /Volumes/*/*.sparsebundle wherever it sat, so horse.sparsebundle on
## ada became a location here -- and every health run pulled it over SMB, 1060 s
## measured. On a share it must not be detected, and add must refuse it and
## name the ssh form instead.
t_test_network_bundles() {
	printf '\nA sparsebundle on a share belongs to its host\n'
	_nb_mt="$MOUNT_TABLE_FILE"; _nb_vd="$VOLUMES_DIR"; _nb_uu="$MAC_UUID"
	MAC_UUID="AAAA1111-2222-3333-4444-555566667777"
	VOLUMES_DIR="$T_ROOT/vols2"
	mkdir -p "$VOLUMES_DIR/timeMachine" "$VOLUMES_DIR/usbdisk"
	t_make_bundle "$VOLUMES_DIR/timeMachine/horse.sparsebundle" "$MAC_UUID" "Mac16,5"
	t_make_bundle "$VOLUMES_DIR/usbdisk/horse.sparsebundle" "$MAC_UUID" "Mac16,5"
	MOUNT_TABLE_FILE="$T_ROOT/nb.table"
	printf '//me@ada/tm on %s (smbfs, nodev, nosuid)\n' "$VOLUMES_DIR/timeMachine" >"$MOUNT_TABLE_FILE"
	printf '/dev/disk9s2 on %s (apfs, local, journaled)\n' "$VOLUMES_DIR/usbdisk" >>"$MOUNT_TABLE_FILE"
	rm -f "$(cache_write_dir)/images.autodetect"

	_nb_det=$(autodetect_images)
	t_eq "the bundle on the share is not detected" \
		"$(printf '%s\n' "$_nb_det" | count_match 'timeMachine/horse.sparsebundle')" "0"
	t_eq "the one on the local disk still is" \
		"$(printf '%s\n' "$_nb_det" | count_match 'usbdisk/horse.sparsebundle')" "1"

	_nb_err=$( ( cmd_add "$VOLUMES_DIR/timeMachine/horse.sparsebundle" fromada ) 2>&1 >/dev/null )
	t_match "add refuses it" "$_nb_err" "on a network share"
	t_match "names the host it is stored on" "$_nb_err" "(ada)"
	t_match "and shows the ssh form" "$_nb_err" "add ada:"
	t_eq "and registered nothing" \
		"$(locations_registered | count_match 'fromada')" "0"

	t_eq "the host behind the share is read from the mount table" \
		"$(network_mount_host "$VOLUMES_DIR/timeMachine")" "ada"

	rm -f "$(cache_write_dir)/images.autodetect"
	rm -rf "$VOLUMES_DIR"
	MOUNT_TABLE_FILE="$_nb_mt"; VOLUMES_DIR="$_nb_vd"; MAC_UUID="$_nb_uu"
	return 0
}

t_test_bundle_ownership() {
	printf '\nSparsebundles: whose backups are these\n'
	_saved="$MAC_UUID"
	MAC_UUID="AAAA1111-2222-3333-4444-555566667777"

	_share="$T_ROOT/share"; mkdir -p "$_share"
	t_make_bundle "$_share/mine.sparsebundle" "$MAC_UUID" "Mac16,5"
	t_make_bundle "$_share/theirs.sparsebundle" "BBBB9999-8888-7777-6666-555544443333" "Mac14,2"
	mkdir -p "$_share/notabundle.sparsebundle"   # no MachineID.plist at all

	t_eq "my own bundle is recognised" \
		"$(bundle_is_mine "$_share/mine.sparsebundle" && echo mine || echo other)" "mine"
	t_eq "another Mac's is not" \
		"$(bundle_is_mine "$_share/theirs.sparsebundle" && echo mine || echo other)" "other"
	t_eq "and neither is something without a MachineID" \
		"$(bundle_is_mine "$_share/notabundle.sparsebundle" && echo mine || echo other)" "other"
	t_eq "the host UUID is read back" \
		"$(bundle_host_uuid "$_share/theirs.sparsebundle")" "BBBB9999-8888-7777-6666-555544443333"

	## what add shows before asking, without attaching anything
	_show=$(bundle_show "$_share/mine.sparsebundle" 2>&1)
	t_match "the summary says whose it is" "$_show" "THIS Mac"
	t_match "and names the model" "$_show" "Mac16,5"
	_show=$(bundle_show "$_share/theirs.sparsebundle" 2>&1)
	t_match "a foreign one is marked as such" "$_show" "another Mac"

	MAC_UUID="$_saved"
}

## add pointed at a directory full of bundles asks about each in turn.
t_test_add_picker() {
	printf '\nadd on a directory of bundles\n'
	_saved="$MAC_UUID"
	MAC_UUID="AAAA1111-2222-3333-4444-555566667777"
	_share="$T_ROOT/share2"; mkdir -p "$_share"
	t_make_bundle "$_share/one.sparsebundle" "$MAC_UUID" "Mac16,5"
	t_make_bundle "$_share/two.sparsebundle" "BBBB9999-8888-7777-6666-555544443333" "Mac14,2"
	_lf=$(locations_file)
	_before=$(cat "$_lf" 2>/dev/null)

	## no terminal: it must not guess, it must name them
	_out=$( ( cmd_add "$_share" ) </dev/null 2>&1 )
	t_match "with nothing to answer with, it lists them instead of choosing" "$_out" "add one by name"
	t_eq "and registers nothing" "$(cat "$_lf" 2>/dev/null)" "$_before"

	## skip the first, add the second, then quit
	_out=$( printf 's\na\n' | ( cmd_add "$_share" ) 2>&1 )
	t_match "it walks through each bundle" "$_out" "\[1/2\]"
	t_match "and the second one too" "$_out" "\[2/2\]"
	t_eq "the skipped bundle was not registered" \
		"$(count_match 'one.sparsebundle' < "$_lf")" "0"
	t_eq "the chosen one was" "$(count_match 'two.sparsebundle' < "$_lf")" "1"

	## quitting stops immediately
	_before=$(cat "$_lf" 2>/dev/null)
	_out=$( printf 'q\n' | ( cmd_add "$_share" ) 2>&1 )
	t_eq "quit registers nothing more" "$(cat "$_lf" 2>/dev/null)" "$_before"

	MAC_UUID="$_saved"
}

## a minimal but real sparsebundle: the two plists my-tm reads
t_make_bundle() {
	_b="$1"; _host="$2"; _model="$3"
	mkdir -p "$_b/bands"
	cat >"$_b/Info.plist" <<_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>band-size</key><integer>268435456</integer>
	<key>diskimage-bundle-type</key><string>com.apple.diskimage.sparsebundle</string>
	<key>size</key><integer>11399877943296</integer>
	<key>uuid</key><string>d3da6a2f-7bd7-4db1-bd52-295f50474ff5</string>
</dict></plist>
_EOF
	cat >"$_b/com.apple.TimeMachine.MachineID.plist" <<_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>com.apple.backupd.HostUUID</key><string>$_host</string>
	<key>com.apple.backupd.ModelID</key><string>$_model</string>
	<key>VerificationState</key><integer>1</integer>
</dict></plist>
_EOF
	return 0
}

## REGRESSION: an image attached by a run that was killed had no record, and
## the sweep only releases what it has a record of -- so it would have stayed
## attached indefinitely.
t_test_image_orphan_adoption() {
	printf '\nAn untracked attach is adopted, not abandoned\n'
	_saved="$MAC_UUID"; MAC_UUID="AAAA1111-2222-3333-4444-555566667777"
	_share="$T_ROOT/share3"; mkdir -p "$_share"
	t_make_bundle "$_share/orphan.sparsebundle" "$MAC_UUID" "Mac16,5"
	printf 'orphanloc\t%s/orphan.sparsebundle\t\n' "$_share" >>"$T_ROOT/cache/locations.tsv"

	## pretend hdiutil reports it as attached -- as a real plist, because that
	## is what image_mountpoint parses
	{
		printf '#!/bin/sh\n'
		printf 'printf "hdiutil %%s\\n" "$*" >>"%s"\n' "$(t_calls)"
		# shellcheck disable=SC2016  # writing a script: $1 is the STUB's argument
		printf 'if [ "$1" = "info" ]; then cat <<XEOF\n'
		printf '<?xml version="1.0" encoding="UTF-8"?>\n'
		printf '<plist version="1.0"><dict><key>images</key><array><dict>\n'
		printf '<key>image-path</key><string>%s/orphan.sparsebundle</string>\n' "$_share"
		printf '<key>system-entities</key><array><dict>\n'
		printf '<key>mount-point</key><string>/Volumes/Orphan</string>\n'
		printf '</dict></array></dict></array></dict></plist>\n'
		printf 'XEOF\n'
		printf 'fi\n'
		printf 'exit 0\n'
	} >"$(t_stub_dir)/hdiutil"
	chmod 0755 "$(t_stub_dir)/hdiutil"

	_f=$(mounts_file); : >"$_f"
	t_eq "nothing is tracked to begin with" "$(mounts_read_all | count_lines)" "0"
	images_adopt_orphans >/dev/null 2>&1
	t_eq "the untracked attach is now tracked" \
		"$(mounts_read_all | count_match 'image')" "1"
	_ttl=$(mounts_read_all | awk -F'\t' '$7 ~ /image/ {print $5}')
	t_eq "with the image grace period" "$_ttl" "$IMAGE_GRACE"

	## and adopting twice must not duplicate it
	images_adopt_orphans >/dev/null 2>&1
	t_eq "adopting again changes nothing" "$(mounts_read_all | count_match 'image')" "1"

	rm -f "$(t_stub_dir)/hdiutil"
	: >"$_f"
	grep -v '^orphanloc' "$T_ROOT/cache/locations.tsv" >"$T_ROOT/l3.tmp" &&
		mv "$T_ROOT/l3.tmp" "$T_ROOT/cache/locations.tsv"
	MAC_UUID="$_saved"
}

## REGRESSION: pruning wrote its scratch files INSIDE the version-store
## directory. A location indexed before the version store existed has coverage
## but no such directory, so the very first thing index did was fail with a
## shell error and prune nothing.
t_test_prune_without_version_store() {
	printf '\nPruning a location that has no version store yet\n'
	_cov=$(index_covered_file store)
	need_dir "$(dirname "$_cov")"
	_d=$(vs_dir store)
	rm -rf "$_d"          # coverage exists, version store does not
	_live=$(snap_names store | LC_ALL=C sort)
	{ printf '%s\n' "$_live"; printf '2020-01-01-000000\n'; } >"$_cov"

	_err=$( ( vs_prune store ) 2>&1 >/dev/null )
	t_eq "it does not fail" "$(printf '%s' "$_err" | count_match 'No such file')" "0"
	t_eq "and still prunes what is gone" "$(count_match '2020-01-01' < "$_cov")" "0"
	t_eq "keeping what exists" "$(count_lines < "$_cov")" "$(printf '%s\n' "$_live" | count_lines)"
	rm -f "$_cov"
}

## REGRESSION: a CHANGED file was recorded as changed and removed at once,
## because removals were computed by comparing whole lines: the old line is
## gone, so every changed path looked deleted. An absent row sorts before a
## real one, so the phantom won -- my-tm reported a backup as not holding a
## file it plainly held. Verified against a real store: 2.26M such rows.
t_test_delta_removals_by_path() {
	printf '\nDeltas: changed is not removed\n'
	_d=$(vs_dir store); rm -rf "$_d"; need_dir "$_d"

	## walk 1: two files. walk 2: one changed, one deleted, one new.
	_w1=$(mktemp "$T_ROOT/w1.XXXXXX"); _w2=$(mktemp "$T_ROOT/w2.XXXXXX")
	printf '/a/changed\t100\t1000\n/a/deleted\t200\t2000\n' >"$_w1"
	printf '/a/changed\t999\t9999\n/a/new\t300\t3000\n' >"$_w2"

	vs_record_snapshot store 2026-01-01-000000 "$_w1" >/dev/null 2>&1
	vs_record_snapshot store 2026-01-02-000000 "$_w2" >/dev/null 2>&1
	t_eq "the delta is stored compressed" \
		"$([ -f "$_d/d.2026-01-02-000000.tsv.gz" ] && echo gz || echo missing)" "gz"
	## read it back uncompressed, as a store written before compression holds it
	_dl="$_d/d.2026-01-02-000000.tsv"
	gzip -cd <"$_dl.gz" >"$_dl" && rm -f "$_dl.gz"

	t_eq "the changed file is recorded with its new size" \
		"$(awk -F'\t' '$1 == "/a/changed" {print $2}' "$_dl")" "999"
	t_eq "and NOT also as removed" \
		"$(awk -F'\t' '$1 == "/a/changed" && $2 == "-"' "$_dl" | count_lines)" "0"
	t_eq "the genuinely deleted file IS marked absent" \
		"$(awk -F'\t' '$1 == "/a/deleted" && $2 == "-"' "$_dl" | count_lines)" "1"
	t_eq "the new file is recorded" \
		"$(awk -F'\t' '$1 == "/a/new" {print $2}' "$_dl")" "300"

	## and what a lookup reconstructs must say the changed file is THERE
	_v=$(vs_versions_for store /a/changed)
	t_eq "the reconstruction reports it present" \
		"$(printf '%s\n' "$_v" | awk -F'\t' '$1 == "2026-01-02-000000" {print $2}')" "999"
	t_eq "and the deleted one absent" \
		"$(vs_versions_for store /a/deleted | awk -F'\t' '$1 == "2026-01-02-000000" {print $2}')" "-"

	## the repair mends a store already written the wrong way
	printf '/a/changed\t-\t-\n' >>"$_dl"
	rm -f "$_d/.repaired.$VS_REPAIR"
	vs_repair_deltas store
	t_eq "a phantom removal is repaired away" \
		"$(awk -F'\t' '$1 == "/a/changed" && $2 == "-"' "$_dl" | count_lines)" "0"
	t_eq "while the real row survives" \
		"$(awk -F'\t' '$1 == "/a/changed" && $2 == "999"' "$_dl" | count_lines)" "1"
	t_eq "and a genuine removal is left alone" \
		"$(awk -F'\t' '$1 == "/a/deleted" && $2 == "-"' "$_dl" | count_lines)" "1"
	rm -rf "$_d" "$_w1" "$_w2"
}

## REGRESSION: every delta was taken against the WALK before it, while a lookup
## replays them by NAME, i.e. in time. index --all walks the older snapshots
## after the newer ones are indexed, and from then on a snapshot inherited what
## a later walk had seen: a file reported in a backup that never held it.
## Adversarial: the walk order is newest, oldest, then the gaps -- exactly what
## INDEX_BASELINES followed by --all produces.
t_test_versions_any_walk_order() {
	printf '\nThe version store answers the same whatever order the snapshots were walked in\n'
	_d=$(vs_dir store); rm -rf "$_d"
	_wo=$(mktemp -d "$T_ROOT/wo.XXXXXX")
	## /f grows 1..4, /g exists only in the 2nd, /h never changes
	for _i in 1 2 3 4; do
		{ printf '/f\t%s\t%s0\n' "$_i" "$_i"
		  [ "$_i" = 2 ] && printf '/g\t5\t50\n'
		  printf '/h\t7\t70\n'; } | LC_ALL=C sort >"$_wo/$_i"
	done
	_want="1:/f=1 2:/f=2 3:/f=3 4:/f=4 1:/g=- 2:/g=5 3:/g=- 4:/g=- 1:/h=7 2:/h=7 3:/h=7 4:/h=7 "
	_wo_got() {
		for _wp in /f /g /h; do
			vs_versions_for store "$_wp" | LC_ALL=C sort |
				awk -F'\t' -v p="$_wp" '{printf "%s:%s=%s ", substr($1, 10, 1), p, $2}'
		done
	}
	for _i in 3 1 4 2; do
		vs_record_snapshot store "2026-01-0$_i-000000" "$_wo/$_i" >/dev/null 2>&1
	done
	t_eq "every snapshot reports what it held" "$(_wo_got)" "$_want"
	t_eq "the baseline is the earliest snapshot" "$(cat "$_d/base.ts")" "2026-01-01-000000"
	t_eq "each delta holds only its own change (3 after 2: /f changed, /g gone)" \
		"$(gzip -cd <"$_d/d.2026-01-03-000000.tsv.gz" | count_lines)" "2"
	t_eq "no copy of the store is left behind" \
		"$(for _x in "$_d".*; do [ -e "$_x" ] && echo "$_x"; done | count_lines)" "0"

	## a store from before: uncompressed deltas against the walk, replayed from
	## the baseline in name order -- walked 3, then 1, then 4
	rm -rf "$_d"; need_dir "$_d"
	vs_write_baseline "$_d" "$_wo/3" >/dev/null 2>&1
	printf '2026-01-03-000000\n' >"$_d/base.ts"
	vs_diff "$_wo/3" "$_wo/1" >"$_d/d.2026-01-01-000000.tsv"
	vs_diff "$_wo/1" "$_wo/4" >"$_d/d.2026-01-04-000000.tsv"
	gzip -c <"$_wo/4" >"$_d/.prev.gz"
	_want_old="1:/f=1 3:/f=3 4:/f=4 1:/g=- 3:/g=- 4:/g=- 1:/h=7 3:/h=7 4:/h=7 "
	t_eq "(the old store answers right before conversion)" "$(_wo_got)" "$_want_old"
	vs_record_snapshot store 2026-01-02-000000 "$_wo/2" >/dev/null 2>&1
	t_eq "converted, then filled in: every snapshot still reports what it held" \
		"$(_wo_got)" "$_want"
	t_eq "nothing uncompressed is left" \
		"$(for _x in "$_d"/*.tsv; do [ -e "$_x" ] && echo "$_x"; done | count_lines)" "0"
	t_eq "and the untagged newest copy is gone too" \
		"$([ -f "$_d/.prev.gz" ] && echo left || echo gone)" "gone"

	## rebuilding a snapshot: a later row wins, and within one delta a real row
	## beats an absent one for the same path, whichever sorts first
	t_eq "a rebuilt snapshot keeps a file one delta has both ways" \
		"$(printf '0\t/k\t1\t10\n1\t/k\t-\t-\n1\t/k\t2\t20\n0\t/x\t3\t30\n1\t/x\t-\t-\n' | vs_fold | tr '\t\n' ', ')" \
		"/k,2,20 "

	## a rewrite that died between its two renames puts the original back
	_dead=$(sh -c 'echo $$')
	mv "$_d" "$_d.old.$_dead"
	vs_recover "$_d"
	t_eq "an interrupted swap is undone" "$(_wo_got)" "$_want"
	rm -rf "$_d" "$_wo"
}

## A lookup answered from the index replayed the index's deltas on EVERY run:
## on horse that is 50 MB of them, 10 s of CPU for one path, root's run and
## every user's alike, although nothing was read live. Answers from the index
## are kept like any other now. Adversarial: the replay is counted -- once on
## the first lookup, never on the second -- and the table must not change.
t_test_index_answers_are_kept() {
	printf '\nAn answer from the index is kept, not worked out again\n'
	_ik_n="$T_ROOT/ik.replays"; : >"$_ik_n"
	_ik_rows=$(snapshots_get store | cut -f2)
	# shellcheck disable=SC2329  # stands in for the index: counts, and answers every snapshot
	_ik_run() { (
		vs_versions_for() { echo x >>"$_ik_n"; printf '%s\n' "$_ik_rows" | awk 'NF {print $1 "\t4242\t1700000000"}'; }
		cmd_lookup /Users/u/kept.txt store
	) 2>&1; }
	_ik_1=$(_ik_run)
	t_eq "the first lookup works it out from the index, once" "$(count_lines <"$_ik_n")" "1"
	_ik_2=$(_ik_run)
	t_eq "the second does not replay the index at all" "$(count_lines <"$_ik_n")" "1"
	t_eq "(and answers the same)" "$_ik_2" "$_ik_1"
	t_match "(which is a real answer)" "$_ik_1" "4[.]14K"
	rm -f "$_ik_n"
}

## The space a location has was read from TWO series -- the table's "??" from
## the shared cache, the growth line under it from this user's own -- so a
## status contradicted itself: "966.7G??" above "1.86T free". One series now,
## merged from every cache. Adversarial: the newest sample sits in the cache
## the OTHER reader used to ignore, so a reader still reading one file alone
## reports the other number.
t_test_space_is_one_series() {
	printf '\nThe space of a location is one series, wherever it was sampled\n'
	_ss_h=awaystore
	_ss_save=$(cat "$T_ROOT/cache/locations.tsv")
	printf '%s\t%s\t\n' "$_ss_h" "$T_ROOT/gone-away" >>"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	## the NEWEST sample in this user's own cache, the older one in the shared
	## cache: a reader that consults only one of the two answers with the other
	printf '%s\t2000000000000\t1800000000000\t1\t-\n' "$(( $(now_epoch) - 300000 ))" \
		>"$CACHE_DIR/usage.$_ss_h.tsv"
	printf '%s\t3000000000000\t900000000000\t1\t-\n' "$(( $(now_epoch) - 100000 ))" \
		>"$CACHE_DIR_USER/usage.$_ss_h.tsv"
	t_eq "the newest sample wins, wherever it was written" \
		"$(usage_last "$_ss_h" | cut -f3)" "900000000000"
	t_eq "and the growth line reports that same free space" \
		"$(usage_trend "$_ss_h" | cut -f2)" "900000000000"
	t_eq "(it saw both samples, not one)" "$(usage_trend "$_ss_h" | cut -f5)" "2"
	_ss_out=$(cmd_status "$_ss_h" 2>&1)
	_ss_n=$(human_bytes 900000000000)
	t_eq "the table and the line under it name the same number" \
		"$(printf '%s\n' "$_ss_out" | count_match "$_ss_n")" "2"
	t_eq "(and the stale one is named nowhere)" \
		"$(printf '%s\n' "$_ss_out" | count_match "$(human_bytes 1800000000000)")" "0"
	rm -f "$CACHE_DIR_USER/usage.$_ss_h.tsv" "$CACHE_DIR/usage.$_ss_h.tsv"
	printf '%s\n' "$_ss_save" >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
}

## A remote read that FAILED was reported as "the host has not read it yet",
## which sent the reader to "ls it once" while the truth was that my-tm was
## no longer at the path recorded for that host -- every remote call failing.
## Adversarial: a read that genuinely finds nothing must keep the old wording.
t_test_remote_failure_is_not_unread() {
	printf '\nA remote read that failed says so, and what to do about it\n'
	# shellcheck disable=SC2329  # stand-ins: the host answers, the call fails
	_rf_out=$( ( remote_reachable() { return 0; }
	             remote_run() { printf 'no such file or directory: /LINKS/sbin/my-tm\n' >&2; return 127; }
	             cmd_status remote ) 2>&1 )
	t_match "it says the read failed, and why" "$_rf_out" \
		"reading it on host1 failed: .*no such file or directory"
	t_match "and names the command that puts it right" "$_rf_out" "[-][-]install host1 go"
	t_eq "it is NOT called 'not read yet'" \
		"$(printf '%s\n' "$_rf_out" | count_match 'has not read it yet')" "0"
	# shellcheck disable=SC2329  # the other case: the call works, nothing is there
	_rf_ok=$( ( remote_reachable() { return 0; }
	            remote_run() { return 0; }
	            cmd_status remote ) 2>&1 )
	t_match "a read that works but finds nothing keeps its own wording" "$_rf_ok" \
		"host1 has not read it yet"
	t_eq "(and claims no failure)" \
		"$(printf '%s\n' "$_rf_ok" | count_match 'failed:')" "0"
}

## The suite writes its shared cache itself, so it never saw what every
## non-root run on a real machine sees: a shared cache that belongs to root.
## On horse that printed "cannot create .../versions.gen: Permission denied"
## once per snapshot. Adversarial: the real script, as a separate process with
## its own config, first fills the shared cache, which is then made read-only
## and left one version-store generation behind -- the state after an update --
## and every command a user runs must print nothing on stderr but my-tm's own
## messages, and must not read the stale store.
t_test_user_on_a_root_cache() {
	printf '\nA user run against a shared cache it may not write\n'
	_ur="$T_ROOT/ur"; mkdir -p "$_ur/nosite" "$_ur/ucache"
	{
		printf 'CACHE_DIR="%s"\nCACHE_DIR_USER="%s"\n' "$T_ROOT/cache" "$_ur/ucache"
		## a mount tree of its own: what it builds must not change later tests
		printf 'MOUNT_ROOT="%s"\nLOG_DIR="%s"\nFIRMLINK="%s"\n' "$_ur/mount" "$_ur/log" "$_ur/mount"
	} >"$_ur/conf"
	# shellcheck disable=SC2069  # stderr ONLY: that is what is being judged
	_ur_run() { MY_TM_CONFIG="$_ur/conf" dash "$T_MYTM" "$@" 2>&1 >/dev/null; }
	## anything but my-tm's own prefixes is a leak: a shell error, a tool's
	_ur_leaks() { printf '%s\n' "$1" | grep -v -e '^ !!! ' -e '^ --> ' -e '^ >>> ' -e '^    > ' \
		-e '^ ~~~ ' -e '^ERROR ' -e '^$' -e '^  *[^ ]' || true; }

	## as the owner: fill the shared cache, then leave the store one generation old
	_ur_run status >/dev/null; _ur_run ls store >/dev/null
	_ur_id=$(snapshots_get store | head -n 1 | cut -f4)
	mkdir -p "$T_ROOT/cache/index"
	printf 'store\t2026-08-20-155805\t/Users/u/stale\t1\t999\t1\n' >>"$T_ROOT/cache/index/versions.tsv"
	printf '%s\n' "$(( VS_GENERATION - 1 ))" >"$T_ROOT/cache/index/versions.gen"
	chmod -R a-w "$T_ROOT/cache"

	for _ur_c in "status" "ls store" "ls" "--cached ls store" "show $_ur_id" \
	             "find stale store" "lookup /Users/u/stale store" "health store" \
	             "refresh store" "index store"; do
		# shellcheck disable=SC2086  # the command words are split on purpose
		_ur_err=$(_ur_run $_ur_c)
		t_eq "$_ur_c: nothing on stderr but my-tm's own lines" "$(_ur_leaks "$_ur_err")" ""
	done
	# shellcheck disable=SC2086
	t_match "(index still refuses, naming the root command)" "$(_ur_run index store)" "rerun as root"
	t_eq "the stale store is not believed" \
		"$(vs_lookup store 2026-08-20-155805 /Users/u/stale 2>/dev/null)" ""
	chmod -R u+w "$T_ROOT/cache"
	t_eq "(and it is still there for its owner to discard)" \
		"$(count_match '/Users/u/stale' <"$T_ROOT/cache/index/versions.tsv")" "1"
	rm -f "$T_ROOT/cache/index/versions.tsv" "$T_ROOT/cache/index/versions.gen"
	rm -rf "$_ur"
}

## Two runs at once -- root and a user -- and the user's run recorded a file
## that was plainly there as "absent" in three snapshots, for good: every stat
## that failed became "absent", whatever the reason. Adversarial: a file that
## cannot be read (permission), and one whose volume is gone (released while it
## was read), must be neither "absent" nor stored; a genuinely missing file in
## a readable volume still is.
t_test_failed_read_is_not_absent() {
	printf '\nA read that fails is not an absent file\n'
	_fa="$T_ROOT/fa"; mkdir -p "$_fa/w" "$_fa/vol/here" "$_fa/vol/locked"
	printf 'x' >"$_fa/vol/here/f"; printf 'y' >"$_fa/vol/locked/f"; chmod 000 "$_fa/vol/locked"
	{
		printf '2026-01-04-000000\t4\tp4\t%s\t%s\n' "$_fa/vol/here/f" "$_fa/vol"
		printf '2026-01-03-000000\t3\ta3\t%s\t%s\n' "$_fa/vol/here/gone" "$_fa/vol"
		printf '2026-01-02-000000\t2\tl2\t%s\t%s\n' "$_fa/vol/locked/f" "$_fa/vol"
		printf '2026-01-01-000000\t1\tu1\t%s\t%s\n' "$_fa/unmounted/here/f" "$_fa/unmounted"
	} >"$_fa/w/paths"
	: >"$_fa/w/known"; : >"$_fa/w/mnts"
	_fa_err=$(lookup_flush "$_fa/w" flushloc /here/f 2>&1 >/dev/null)
	chmod 700 "$_fa/vol/locked"
	t_eq "a file that is there is read" \
		"$(awk -F'\t' '$3 == "p4" {print $5}' "$_fa/w/known")" "1"
	t_eq "a file missing from a readable volume is absent" \
		"$(awk -F'\t' '$3 == "a3" {print $5}' "$_fa/w/known")" "-"
	t_eq "one that cannot be read is NOT absent" \
		"$(awk -F'\t' '$3 == "l2"' "$_fa/w/known" | count_lines)" "0"
	t_eq "nor one whose volume is gone" \
		"$(awk -F'\t' '$3 == "u1"' "$_fa/w/known" | count_lines)" "0"
	t_eq "and neither is stored" \
		"$(awk -F'\t' '$1 == "flushloc" && ($2 == "2026-01-02-000000" || $2 == "2026-01-01-000000")' "$(vs_file)" | count_lines)" "0"
	t_match "each is said, with why" "$_fa_err" "could not read it in 2026-01-02_0000.00: Permission denied"
	t_match "(the one whose volume went, too)" "$_fa_err" "could not read it in 2026-01-01_0000.00"
	rm -rf "$_fa"
}

## The name index is expensive and walked as root: a non-root run builds no
## private one -- it would be a second copy, and an incomplete one, missing
## whatever that user may not read. Adversarial: the refusal must come BEFORE
## anything is walked, and an index that exists outside the shared directory
## must not be searched.
t_test_index_is_shared_only() {
	printf '\nThe name index exists once, shared, and only root builds it\n'
	mkdir -p "$(index_dir)"
	chmod 0550 "$(index_dir)"
	: >"$(t_calls)"
	_is_out=$( ( cmd_index store ) 2>&1 )
	chmod 0750 "$(index_dir)"
	t_match "a run that may not write it refuses, naming the root command" "$_is_out" \
		"is the shared name index: needs root -- rerun as root: .* index store"
	t_eq "and walks nothing first" "$(count_match 'mount_apfs' <"$(t_calls)")" "0"
	t_eq "(nor builds a private one)" \
		"$(for _x in "$CACHE_DIR_USER"/index/store*.db; do [ -e "$_x" ] && echo "$_x"; done | count_lines)" "0"
	mkdir -p "$CACHE_DIR_USER/index"; : >"$CACHE_DIR_USER/index/store.db"
	t_eq "an index outside the shared directory is not searched" \
		"$(index_dbs store | tr ':' '\n' | count_match "$CACHE_DIR_USER")" "0"
	rm -f "$CACHE_DIR_USER/index/store.db"
}

## REGRESSION: presence was decided by the INODE field, but the version store
## holds path, size and mtime and has no inode -- so every snapshot the index
## answered was reported "absent" no matter what it held, which made a
## 25-hour index worse than useless: confidently wrong.
t_test_presence_by_size_not_inode() {
	printf '\nPresence is decided by size, not inode\n'
	_w="$T_ROOT/pres"
	## rows as cmd_lookup builds them: ts, epoch, id, inode, size, mtime
	{
		printf '2026-08-03-000000\t300\tc3\t-\t205797\t1787660725\n'
		printf '2026-08-02-000000\t200\tb2\t-\t-\t-\n'
		printf '2026-08-01-000000\t100\ta1\t99\t7466\t1748518711\n'
	} >"$_w"
	_out=$(while IFS="$(printf '\t')" read -r _ts _ep _id _i _s _m; do
		if [ "${_s:--}" = "-" ]; then printf '%s absent\n' "$_id"
		else printf '%s present\n' "$_id"; fi
	done <"$_w")
	t_match "an index row with no inode is still PRESENT" "$_out" "c3 present"
	t_match "a row with no size is absent" "$_out" "b2 absent"
	t_match "a live-read row is present too" "$_out" "a1 present"
	t_eq "nothing is called absent merely for lacking an inode" \
		"$(printf '%s\n' "$_out" | count_match 'absent')" "1"
	rm -f "$_w"
}

## A <ts>.previous directory is normal housekeeping -- the working copy Time
## Machine keeps of the last completed backup -- so it must not be reported as
## a state. Only in-progress and interrupted backups are conditions.
t_test_previous_is_not_a_state() {
	printf '\nA .previous working copy is not a condition\n'
	mkdir -p "$T_ROOT/store/2026-08-26-231818.previous"
	_st=$(snap_states store)
	t_eq "a .previous directory is not reported" \
		"$(printf '%s\n' "$_st" | count_match 'previous')" "0"
	t_match "while an interrupted backup still is" "$_st" "interrupted"
	t_match "and one in progress too" "$_st" "inprogress"
	rmdir "$T_ROOT/store/2026-08-26-231818.previous"
}

## REGRESSION: a mangled comment left a bare word in the --version arm, which
## the shell tried to run. The output still looked right, so nothing caught it.
## The post-backup disk action.  Adversarial first: the failure that matters
## is not "eject did not run", it is my-tm running the WRONG action while
## reporting the right one -- ejecting a disk whose policy says unmount, or
## touching a disk the flag file says to leave alone.  Every case asserts the
## diskutil call that reached the stub, never what my-tm said it did.
## A sparsebundle on a share takes minutes to attach and hdiutil says nothing
## while it does, so my-tm now reports elapsed time. The danger in adding ANY
## output here is the bug the stderr rule exists for: image_attach is called
## inside $(...) for the path it prints, so a progress line on stdout becomes
## part of the mountpoint. Both halves are asserted -- that it speaks, and
## that speaking does not corrupt the value.
## REGRESSION: lsof enumerates EVERY mount, so one unresponsive filesystem
## anywhere wedges it in an uninterruptible wait that no signal can clear --
## observed live, where even `lsof /tmp` never returned. The sweep runs from a
## daemon every MAINT_INTERVAL seconds, so an unbounded wait there stops the
## daemon for good. Adversarial first: the test is the lsof that NEVER answers.
## REGRESSION: --install built the /tm tree, which reads every store. On a
## fresh install nothing is cached, so it attached a sparsebundle over a share
## and sat for minutes on work the maintenance job does on its first run.
## cmd_install writes /etc/synthetic.conf and LaunchDaemons, so it cannot run
## here; this reads its body from the script instead.
## REGRESSION: launchd starts a daemon with no HOME, and under set -u the first
## "$HOME" in the defaults killed the script before it did anything -- every
## job --install wrote exited 1 at once. Adversarial: run the WHOLE script in
## that environment, not a unit of it, since the crash is at load time.
## REGRESSION: the sparsebundle list was built in /tmp and moved into the
## cache, keeping mktemp's 0600 -- unreadable to the group like the rest.
t_test_autodetect_mode() {
	printf '\nThe sparsebundle list follows its directory\n'
	_am_save="$MAC_UUID"; MAC_UUID="00000000-0000-0000-0000-000000000000"
	_am_f="$(cache_write_dir)/images.autodetect"
	rm -f "$_am_f"
	chmod 0750 "$(cache_write_dir)" 2>/dev/null
	autodetect_images >/dev/null 2>&1
	t_eq "it is written, even when empty" "$([ -f "$_am_f" ] && echo yes)" "yes"
	t_eq "and group-readable like its directory" \
		"$(stat -f '%Sp' "$_am_f")" "-rw-r-----"
	MAC_UUID="$_am_save"
}

## REGRESSION: an unreadable shared cache was reported as "no integrity header",
## sending anyone who looked after a malformed file that was not malformed.
t_test_cache_unreadable() {
	printf '\nA cache that cannot be read says so\n'
	if is_root; then
		t_skip "an unreadable cache" "root reads every file"
		return 0
	fi
	_cu_f="$T_ROOT/unreadable.cache"
	printf '%s x\nrow\n' "$CACHE_MAGIC" >"$_cu_f"
	chmod 0000 "$_cu_f"
	_cu_err=$( (DBG=1; cache_read_checked "$_cu_f") 2>&1 >/dev/null )
	chmod 0600 "$_cu_f"
	t_match "the real cause is reported" "$_cu_err" "cannot read"
	t_eq "not a malformed file" \
		"$(printf '%s\n' "$_cu_err" | count_match 'no integrity header')" "0"
	rm -f "$_cu_f"
}

## REGRESSION: --install copied the config it found in the site directory into
## SITE_CONF_DIR as a second copy that would drift, then warned that a plain run
## would not find a config it had just found. It copies only when a plain run
## finds none, and never overwrites a different file.
t_test_install_config() {
	printf '\n--install and the config it was run with\n'
	_ic_root="$T_ROOT/icfg"; rm -rf "$_ic_root"
	mkdir -p "$_ic_root/site" "$_ic_root/write" "$_ic_root/home" "$_ic_root/src"
	_ic_s="$_ic_root/src/my-tm.local.conf"
	printf 'CACHE_TTL=1\n' >"$_ic_s"
	## scratch search directories only: the real site directory on the machine
	## running the suite must take no part. Saved and restored explicitly, so
	## nothing leaks into the tests that run after this one.
	_ic_run() {
		_ic_v1="$CONFIG_SEARCH_DIR"; _ic_v2="$CONFIG_OFFER_DIR"
		_ic_v4="$HOME"
		_ic_v5="${MY_TM_CONFIG:-}"; _ic_v6="$CONFIG_FILE"; _ic_v7="$SITE_CONF_DIR"
		CONFIG_SEARCH_DIR="$_ic_root/site"; CONFIG_OFFER_DIR=""
		HOME="$_ic_root/home"
		MY_TM_CONFIG=''; CONFIG_FILE="$_ic_s"; SITE_CONF_DIR="$_ic_root/write"
		install_config "$_ic_s" >"$_ic_root/out" 2>&1
		CONFIG_SEARCH_DIR="$_ic_v1"; CONFIG_OFFER_DIR="$_ic_v2"
		HOME="$_ic_v4"
		MY_TM_CONFIG="$_ic_v5"; CONFIG_FILE="$_ic_v6"; SITE_CONF_DIR="$_ic_v7"
		cat "$_ic_root/out"
	}

	cp "$_ic_s" "$_ic_root/site/my-tm.conf"
	_ic_out=$(_ic_run)
	t_eq "found on the search path: no second copy is made" \
		"$([ -f "$_ic_root/write/my-tm.conf" ] && echo copied || echo none)" "none"
	t_eq "and nothing is flagged" "$(printf '%s\n' "$_ic_out" | count_match '!!!')" "0"

	printf 'CACHE_TTL=2\n' >"$_ic_root/site/my-tm.conf"
	_ic_out=$(_ic_run)
	t_eq "a different one on the search path: still no copy" \
		"$([ -f "$_ic_root/write/my-tm.conf" ] && echo copied || echo none)" "none"
	t_eq "the two are offered for merging" \
		"$(printf '%s\n' "$_ic_out" | count_match "vimdiff $_ic_s $_ic_root/site/my-tm.conf")" "1"
	rm -f "$_ic_root/site/my-tm.conf"

	_ic_out=$(_ic_run)
	t_eq "none on the search path: the config is copied" \
		"$(cat "$_ic_root/write/my-tm.conf" 2>/dev/null)" "CACHE_TTL=1"
	t_eq "and a plain run not looking there is said" \
		"$(printf '%s\n' "$_ic_out" | count_match 'will not look at')" "1"

	printf 'CACHE_TTL=9\n' >"$_ic_root/write/my-tm.conf"
	_ic_out=$(_ic_run)
	t_eq "an existing, different copy is never overwritten" \
		"$(cat "$_ic_root/write/my-tm.conf")" "CACHE_TTL=9"
	t_eq "it is offered for merging instead" \
		"$(printf '%s\n' "$_ic_out" | count_match "vimdiff $_ic_s $_ic_root/write/my-tm.conf")" "1"
	rm -rf "$_ic_root"
}

## The daemons' logs follow LOG_DIR. cmd_install needs root, so its body is read.
## REGRESSION: the job plists captured stderr only, so everything a daemon
## printed on stdout was discarded -- the whole health report included.
## What counts as a network volume. Adversarial: a mount point that is a
## string-prefix of another must not claim it, and a name with a space in it
## must still be matched whole.
## The Full Disk Access launcher. Adversarial where it counts: its arguments
## must arrive intact (one per line, so "a b" cannot silently split); with no
## arguments it must run NOTHING; and a quote in the my-tm path -- pasted into a
## compiler define -- must be refused, not compiled.
## --install and the launcher. Adversarial: the plan must name what the jobs
## will actually run; the plists must switch their program; and a launcher built
## for a DIFFERENT my-tm must count as stale, or an install after moving my-tm
## would keep a launcher that runs the old path.
## Guidance on the job access setting. Adversarial: a hint must come only where
## the setting changed what the jobs could do -- never for a location off the
## network, never for one the jobs can read, and never as a failure.
t_test_job_guidance() {
	printf '\nGuidance on the job access setting\n'
	_jg_tf="$MOUNT_TABLE_FILE"; _jg_a="$JOBS_RUN_WITH_FULL_DISK_ACCESS"
	_jg_mnt="$T_ROOT/jgnet"; mkdir -p "$_jg_mnt/tmdisk"
	MOUNT_TABLE_FILE="$T_ROOT/jg.table"
	printf '//me@ada/tm on %s (smbfs, nodev, nosuid)\n' "$_jg_mnt" >"$MOUNT_TABLE_FILE"
	printf 'jgnet\t%s/tmdisk\t\n' "$_jg_mnt" >>"$T_ROOT/cache/locations.tsv"

	for _jg_c in 0 1; do
		JOBS_RUN_WITH_FULL_DISK_ACCESS=$_jg_c
		printf '%s:%s:%s\n' "$_jg_c" \
			"$( ( jobs_blind_on jgnet ) && echo blind || echo -)" \
			"$( ( jobs_blind_on store ) && echo blind || echo -)"
	done >"$T_ROOT/jg.reasons"
	t_eq "blind without the access, seeing with it -- and never either for a local location" \
		"$(tr '\n' '|' <"$T_ROOT/jg.reasons")" "0:blind:-|1:-:-|"

	HEALTH_RC=0
	health_say hint "x" >/dev/null
	t_eq "a health hint leaves the exit code alone" "$HEALTH_RC" "0"

	JOBS_RUN_WITH_FULL_DISK_ACCESS=0
	_jg_st=$(cmd_status 2>/dev/null)
	t_eq "status names the location the jobs cannot see into" \
		"$(printf '%s\n' "$_jg_st" | count_match 'jgnet is on a network volume the jobs cannot see into')" "1"
	t_eq "and nothing else" "$(printf '%s\n' "$_jg_st" | count_match 'on a network volume the jobs')" "1"
	JOBS_RUN_WITH_FULL_DISK_ACCESS=1
	t_eq "with the access granted, status says nothing about it" \
		"$(cmd_status 2>/dev/null | count_match 'on a network volume the jobs')" "0"

	## the setting is gone, and so is everything it gated: a config that still
	## sets it is stopped rather than silently ignored
	## every other retired name is unset first: err EXITS, so one that this
	## machine's own config still sets would refuse before this one is reached
	# shellcheck disable=SC2034  # config_refuse_old_names reads it through eval
	t_eq "a config still setting JOBS_ACCESS_NETWORK_VOLUMES is refused" \
		"$( ( unset THIN_POLICY_TO_KEEP THIN_POLICY_PER_LOCATION POST_BACKUP \
		            POST_BACKUP_PER_LOCATION HEALTH_MAX_AGE_H AUTODETECT_LOCAL_TM_BACKUPS
		      JOBS_ACCESS_NETWORK_VOLUMES=1; config_refuse_old_names ) 2>&1 |
		    count_match 'JOBS_ACCESS_NETWORK_VOLUMES is no longer read')" "1"
	## anchored on the DEFINITIONS, so this line's own pattern cannot match
	t_eq "and the gate it drove is gone with it" \
		"$(grep -cE '^(jobs_skip_reason|job_skips_location|slow_attaches_today)\(\) \{$|^SLOW_ATTACH_S=' "$T_MYTM")" "0"
	## the refusal reads the name through eval, so what must be zero is any
	## EXPANSION of it -- pattern in two pieces so this line cannot match itself
	_jg_v='\$\{?'"JOBS_ACCESS_NETWORK_VOLUMES"
	t_eq "and nothing reads it any more" "$(grep -cE "$_jg_v" "$T_MYTM")" "0"

	rm -f "$T_ROOT/jg.reasons" "$MOUNT_TABLE_FILE"
	grep -v '^jgnet	' "$T_ROOT/cache/locations.tsv" >"$T_ROOT/cache/l.jg" &&
		mv "$T_ROOT/cache/l.jg" "$T_ROOT/cache/locations.tsv"
	rm -rf "$_jg_mnt"
	MOUNT_TABLE_FILE="$_jg_tf"; JOBS_RUN_WITH_FULL_DISK_ACCESS="$_jg_a"
}

## --install asks my-fda for the launcher; it builds none of its own. my-fda
## is a stub here that logs what it was asked and answers `status` from a
## file, so each case checks what my-tm ASKED, not what a real my-fda did.
t_test_install_launcher() {
	printf '\n--install and the Full Disk Access launcher, by my-fda\n'
	_il_a="$JOBS_RUN_WITH_FULL_DISK_ACCESS"; _il_l="$JOBS_LAUNCHER"; _il_f="$FDA_CMD"
	_il_bin="${MY_TM_BIN:-}"; _il_prog="${JOB_PROGRAM:-}"; _il_log="${LOG_DIR_ROOT:-}"
	JOBS_LAUNCHER="/Library/PrivilegedHelperTools/my-fda-my-tm"
	JOBS_RUN_WITH_FULL_DISK_ACCESS=0
	t_eq "without the access, the plan says so" \
		"$(install_access_plan 2>&1 | count_match 'JOBS_RUN_WITH_FULL_DISK_ACCESS=0 -- the jobs run my-tm directly')" "1"
	t_match "and -V says what the jobs will not be able to do" \
		"$( ( VRB=1; install_access_plan ) 2>&1 )" "cannot read a store on a network volume"
	JOBS_RUN_WITH_FULL_DISK_ACCESS=1
	t_match "with access on, the plan names the launcher" \
		"$(install_access_plan 2>&1)" "run through /Library/PrivilegedHelperTools/my-fda-my-tm"
	t_eq "and then says nothing about what it cannot do" \
		"$(install_access_plan 2>&1 | count_match 'cannot')" "0"

	MY_TM_BIN="/usr/local/sbin/my-tm"; LOG_DIR_ROOT="$T_ROOT/logs"
	JOB_PROGRAM="$JOBS_LAUNCHER"; _il_ml="$MY_LOAD"; MY_LOAD=""
	job_plist test.launcher.job 120s --maintenance >"$T_ROOT/lj.plist"
	t_eq "the job plist runs the launcher, my-tm's arguments after it" \
		"$(plutil -extract ProgramArguments.0 raw -o - "$T_ROOT/lj.plist") $(plutil -extract ProgramArguments.1 raw -o - "$T_ROOT/lj.plist")" \
		"/Library/PrivilegedHelperTools/my-fda-my-tm --maintenance"
	JOB_PROGRAM=""
	job_plist test.launcher.job 120s --maintenance >"$T_ROOT/lj.plist"
	t_eq "without it, my-tm itself" \
		"$(plutil -extract ProgramArguments.0 raw -o - "$T_ROOT/lj.plist")" "/usr/local/sbin/my-tm"
	rm -f "$T_ROOT/lj.plist"; MY_LOAD="$_il_ml"

	_il_body=$(sed -n '/^cmd_install() {$/,/^}$/p' "$T_MYTM")
	# shellcheck disable=SC2016  # the literal source text is matched, not a variable
	t_eq "--install refuses a launcher directory others can write" \
		"$(printf '%s\n' "$_il_body" | count_match 'path_is_user_writable "$(dirname "$JOBS_LAUNCHER")"')" "1"
	t_match "the default config leaves the jobs without it" "$(cmd_create_config)" "JOBS_RUN_WITH_FULL_DISK_ACCESS=0"
	t_match "...and names my-fda's launcher" "$(cmd_create_config)" \
		'^JOBS_LAUNCHER="/Library/PrivilegedHelperTools/my-fda-my-tm"'

	## the NAME my-fda knows it by -- and the path an older my-tm used, which
	## names no launcher of my-fda's and must stop --install, not be built
	t_eq "my-fda's launcher is known by its name" \
		"$(launcher_name /Library/PrivilegedHelperTools/my-fda-my-tm)" "my-tm"
	t_eq "...the launcher an older my-tm built for itself is none of my-fda's" \
		"$(launcher_name /LINKS/local/sbin/my-tm-launcher || echo none)" "none"
	t_eq "...nor is my-fda- without a name" "$(launcher_name /x/my-fda- || echo none)" "none"
	# shellcheck disable=SC2016  # the literal source text is matched, not a variable
	t_eq "--install stops at such a JOBS_LAUNCHER before it changes anything" \
		"$(printf '%s\n' "$_il_body" | count_match '! launcher_name "$JOBS_LAUNCHER" >/dev/null; then')" "1"

	_il_d="$T_ROOT/il"; mkdir -p "$_il_d"
	cat >"$_il_d/my-fda" <<_EOF
#!/bin/dash
printf '%s\n' "\$*" >>"$_il_d/log"
case "\$1" in
	create) : >"$_il_d/my-fda-\$2"; chmod 755 "$_il_d/my-fda-\$2" ;;
	status) cat "$_il_d/row"; exit "\$(cat "$_il_d/rc")" ;;
esac
exit 0
_EOF
	chmod 755 "$_il_d/my-fda"
	FDA_CMD="$_il_d/my-fda"; JOBS_LAUNCHER="$_il_d/my-fda-my-tm"
	printf '0\n' >"$_il_d/rc"
	printf 'my-tm  /usr/local/sbin/my-tm  current[0abc]  grant 1ba022 allowed[2]  used by ch.x.my-tm  -\n' >"$_il_d/row"

	: >"$_il_d/log"
	JOBS_RUN_WITH_FULL_DISK_ACCESS=1; job_program_install >"$_il_d/out" 2>&1
	t_eq "no launcher: my-fda creates it for this my-tm, then reports on it" \
		"$(tr '\n' '|' <"$_il_d/log")" "create my-tm /usr/local/sbin/my-tm|status my-tm|"
	t_eq "...and the jobs run it, with the access" \
		"$JOB_PROGRAM $JOBS_RUN_WITH_FULL_DISK_ACCESS" "$_il_d/my-fda-my-tm 1"
	t_match "...its row is shown" "$(cat "$_il_d/out")" "launcher:   my-tm  /usr/local/sbin/my-tm  current"

	: >"$_il_d/log"
	JOBS_RUN_WITH_FULL_DISK_ACCESS=1; job_program_install >"$_il_d/out" 2>&1
	t_eq "a launcher there is never rebuilt: a rebuild loses its grant" \
		"$(tr '\n' '|' <"$_il_d/log")" "status my-tm|"

	## a target that merely STARTS like this my-tm is another program
	printf 'my-tm  /usr/local/sbin/my-tm.old  current[0abc]  grant 1ba022 allowed[2]  used by -  -\n' >"$_il_d/row"
	: >"$_il_d/log"
	JOBS_RUN_WITH_FULL_DISK_ACCESS=1; job_program_install >"$_il_d/out" 2>&1
	t_eq "a launcher for another program: the jobs run my-tm without the access" \
		"$JOB_PROGRAM $JOBS_RUN_WITH_FULL_DISK_ACCESS" "/usr/local/sbin/my-tm 0"
	t_match "...the way to rebuild it is printed" "$(cat "$_il_d/out")" \
		"runs another program than /usr/local/sbin/my-tm -- to rebuild it: $FDA_CMD destroy my-tm go"
	t_eq "...and nothing is destroyed or created for it" "$(tr '\n' '|' <"$_il_d/log")" "status my-tm|"

	printf 'my-tm  /usr/local/sbin/my-tm  current[0abc]  grant none  used by -  no grant -> my-fda add x\n' >"$_il_d/row"
	: >"$_il_d/log"
	_il_o=$( (at_terminal() { return 1; }; launcher_install "$JOBS_LAUNCHER" "$MY_TM_BIN") 2>&1)
	t_match "no grant, nobody at the terminal: one TODO names the command" \
		"$_il_o" "ATTENTION TODO: grant it Full Disk Access: $FDA_CMD add $JOBS_LAUNCHER, at the Mac's screen"
	t_eq "...and asks my-fda for nothing more" "$(tr '\n' '|' <"$_il_d/log")" "status my-tm|"
	: >"$_il_d/log"
	_il_o=$( (at_terminal() { return 0; }; launcher_install "$JOBS_LAUNCHER" "$MY_TM_BIN") 2>&1)
	t_eq "no grant, someone at the terminal: my-fda add opens the pane" \
		"$(tr '\n' '|' <"$_il_d/log")" "status my-tm|add $JOBS_LAUNCHER|"
	t_eq "...and no TODO is left" "$(printf '%s\n' "$_il_o" | count_match 'ATTENTION TODO')" "0"

	printf '1\n' >"$_il_d/rc"
	JOBS_RUN_WITH_FULL_DISK_ACCESS=1; job_program_install >"$_il_d/out" 2>&1
	t_eq "my-fda status failing: the launcher there is used as it is" \
		"$JOB_PROGRAM $JOBS_RUN_WITH_FULL_DISK_ACCESS" "$_il_d/my-fda-my-tm 1"
	t_match "...and says so" "$(cat "$_il_d/out")" "status my-tm failed \[1\], the launcher is used as it is"

	rm -f "$_il_d/my-fda-my-tm"; : >"$_il_d/log"
	FDA_CMD="$_il_d/nosuch"
	JOBS_RUN_WITH_FULL_DISK_ACCESS=1; job_program_install >"$_il_d/out" 2>&1
	t_eq "no my-fda here: the jobs run my-tm, the access dropped to 0 for this run" \
		"$JOB_PROGRAM $JOBS_RUN_WITH_FULL_DISK_ACCESS" "/usr/local/sbin/my-tm 0"
	t_match "...in one line naming FDA_CMD" "$(cat "$_il_d/out")" "$_il_d/nosuch is not here (FDA_CMD)"
	t_eq "...and nothing is built" \
		"$(wc -c <"$_il_d/log" | tr -d ' ') $([ -e "$_il_d/my-fda-my-tm" ] && echo built || echo none)" "0 none"

	_il_o=$(launcher_uninstall "$_il_d/my-fda-my-tm" 2>&1)
	t_match "--uninstall without my-fda prints the step" "$_il_o" "ATTENTION TODO: remove the launcher and its grant: $_il_d/nosuch destroy my-tm go"
	FDA_CMD="$_il_d/my-fda"
	launcher_uninstall "$_il_d/my-fda-my-tm" >/dev/null 2>&1
	t_eq "--uninstall: my-fda destroys the launcher with its grant" \
		"$(tr '\n' '|' <"$_il_d/log")" "destroy my-tm go|"
	_il_o=$(launcher_uninstall /LINKS/local/sbin/my-tm-launcher 2>&1)
	t_match "...one of another shape is left to a person" "$_il_o" \
		"ATTENTION TODO: remove /LINKS/local/sbin/my-tm-launcher and its Full Disk Access entry"
	# shellcheck disable=SC2016  # the literal source text is matched, not a variable
	t_eq "...which is what --uninstall calls" \
		"$(sed -n '/^cmd_uninstall() {$/,/^}$/p' "$T_MYTM" | count_match 'launcher_uninstall "$JOBS_LAUNCHER"')" "1"
	rm -rf "$_il_d"

	MY_TM_BIN="$_il_bin"; JOB_PROGRAM="$_il_prog"; LOG_DIR_ROOT="$_il_log"; FDA_CMD="$_il_f"
	JOBS_RUN_WITH_FULL_DISK_ACCESS="$_il_a"; JOBS_LAUNCHER="$_il_l"
}

## The jobs reach an ssh location as root with nobody at the screen, so a
## Little Snitch alert holds them for ever. The rule that counts is ONE shape:
## any program via ssh, any host, the port ssh itself resolves, owner system (or
## anyone). Anything narrower covers some other caller, not the job.
t_test_little_snitch() {
	printf '\n--install writes the Little Snitch rules the jobs need\n'
	_ls_c="$LITTLE_SNITCH"; _ls_d="$T_ROOT/lsn"; mkdir -p -- "$_ls_d"
	_ls_stub="$(t_stub_dir)/ssh"; cp "$_ls_stub" "$T_ROOT/ssh.ls"
	## host1's port is ssh's answer, and an unusual one: a guess of 22 fails
	{
		printf '#!/bin/sh\n'
		# shellcheck disable=SC2016  # the stub's own $1 and $2, expanded when IT runs
		printf '%s\n' '[ "$1" = -G ] && { [ "$2" = host1 ] && printf "user me\nhostname 10.0.0.1\nport 2222\n"; exit 0; }'
		printf 'exec "%s" "$@"\n' "$T_ROOT/ssh.ls"
	} >"$_ls_stub"
	chmod 0755 "$_ls_stub"
	cat >"$_ls_d/lsn" <<EOF
#!/bin/sh
[ "\$1" = list ] && { cat "$_ls_d/list"; exit 0; }
printf '%s\n' "\$*" >>"$_ls_d/log"
exit 0
EOF
	chmod 0755 "$_ls_d/lsn"
	LITTLE_SNITCH="$_ls_d/lsn"

	: >"$_ls_d/list"
	t_eq "no rule: the one for host1's port, as ssh -G resolves it, is missing" \
		"$(snitch_plan 2>&1; printf '[%s]' "$SNITCH_MISSING")" \
		"$(minor "snitch:     any via ssh -> any host, tcp/2222, owner system: missing" 2>&1)
[ 2222]"
	printf 'f0f0f0\tscript /LINKS/bin/my-tm via com.apple.openssh  allow  any  tcp/2222  system
a1a1a1\tany via com.apple.openssh  allow  10.0.0.1  tcp/2222  system
b2b2b2\tany via com.apple.openssh  allow  any  tcp/22  system
c3c3c3\tany via com.apple.openssh  allow  any  tcp/2222  me
d4d4d4\tany via com.apple.curl  allow  any  tcp/2222  system
' >"$_ls_d/list"
	t_eq "...rules of another shape (one script, one address, another port, another owner, curl): still missing" \
		"$(snitch_plan >/dev/null 2>&1; printf '[%s]' "$SNITCH_MISSING")" "[ 2222]"
	printf 'e5e5e5\tany via com.apple.openssh  allow  any  tcp/2222  system\n' >"$_ls_d/list"
	t_eq "...the rule there: in place, nothing missing" \
		"$(snitch_plan 2>&1; printf '[%s]' "$SNITCH_MISSING")" \
		"$(minor "snitch:     any via ssh -> any host, tcp/2222, owner system: in place" 2>&1)
[]"
	printf 'e5e5e5\tany via com.apple.openssh  allow  any  tcp/2222  anyone\n' >"$_ls_d/list"
	t_eq "...owner anyone covers system too" \
		"$(snitch_plan >/dev/null 2>&1; printf '[%s]' "$SNITCH_MISSING")" "[]"

	: >"$_ls_d/list"; rm -f "$_ls_d/log"
	snitch_plan >/dev/null 2>&1; snitch_write >/dev/null 2>&1
	t_eq "go: writes exactly the missing rule" \
		"$(cat "$_ls_d/log" 2>/dev/null)" "allow go any any --port 2222 --via ssh --owner system"
	rm -f "$_ls_d/log"
	LITTLE_SNITCH=""
	t_eq "LITTLE_SNITCH empty: no line, no rule" \
		"$(snitch_plan 2>&1; printf '[%s]' "$SNITCH_MISSING"; snitch_write 2>&1; cat "$_ls_d/log" 2>/dev/null)" "[]"
	# shellcheck disable=SC2016  # the literal source text is matched, not a variable
	t_eq "--install shows the rules in its plan and writes them on go" \
		"$(sed -n '/^cmd_install() {$/,/^}$/p' "$T_MYTM" | count_match 'snitch_plan'):$(sed -n '/^cmd_install() {$/,/^}$/p' "$T_MYTM" | count_match 'snitch_write')" "1:1"

	## A ccc set is a new network program under a new parent. The rule cannot
	## be written from here, so --install must NAME the gap -- silence is how
	## a nightly backup stops talking with no error of its own. Adversarial:
	## it must say nothing when no set runs ccc, or the line is noise nobody
	## reads.
	_ls_sets="$BACKUP_SETS"; _ls_conf="$CONFIG_SOURCED"
	## the case above left LITTLE_SNITCH empty, which would make both checks
	## below pass on an empty string rather than on the behaviour
	LITTLE_SNITCH="$_ls_d/lsn"
	t_eq "no ccc set, nothing said about ccc" \
		"$(snitch_plan 2>&1 | count_match 'ccc')" "0"
	cat >"$_ls_d/ccc.conf" <<-'_EOF'
	set_backup_parameters() {
		case "$1" in
			nightly) BACKUP_ENGINE="ccc" ;;
		esac
	}
	_EOF
	BACKUP_SETS="nightly"; CONFIG_SOURCED=" $_ls_d/ccc.conf"
	t_match "a ccc set with no rule is named" \
		"$(snitch_plan 2>&1)" "runs ccc, and ccc has no rule yet"
	t_match "and the way to find what to allow comes with it" \
		"$(snitch_plan 2>&1)" "log ccc --denied"
	BACKUP_SETS="$_ls_sets"; CONFIG_SOURCED="$_ls_conf"
	rm -f "$_ls_d/ccc.conf"
	LITTLE_SNITCH="$_ls_c"; mv -f "$T_ROOT/ssh.ls" "$_ls_stub"; rm -rf "$_ls_d"
}

## A walk on horse ended with 47 lines of "mount failed" and not one word of
## WHY: mount_apfs's own message was thrown away, so the run that failed could
## not say whether the disk had gone, was busy, or the snapshot was refused.
t_test_mount_failure_says_why() {
	printf '\nA failed snapshot mount says what mount_apfs said\n'
	_mw_stub="$(t_stub_dir)/mount_apfs"; cp "$_mw_stub" "$T_ROOT/mount_apfs.mw"
	printf '#!/bin/sh\necho "mount_apfs: volume could not be mounted: Resource busy" >&2\nexit 75\n' >"$_mw_stub"
	chmod 0755 "$_mw_stub"
	_mw_out=$(snap_mount store 2026-08-20-155805 60 "" "$T_ROOT/mw.mp" 2>&1 >/dev/null; echo "rc $?")
	t_match "the snapshot is still listed: the warning carries mount_apfs's reason" \
		"$_mw_out" "mount failed: com[.]apple[.]TimeMachine[.]2026-08-20-155805[.]backup on .*: mount_apfs: volume could not be mounted: Resource busy"
	t_match "...and the run goes on: snap_mount answers 1" "$_mw_out" "rc 1\$"
	mv -f "$T_ROOT/mount_apfs.mw" "$_mw_stub"
}

## The jobs run my-tm through my-fda's launcher: it refuses any uid but root,
## SPAWNS my-tm, waits for it and exits with its status. A minimal launcher of
## that shape is built here for THIS uid (MY_TM_RUN_UID), so the path my-tm
## takes under launchd is exercised without root or a grant.
t_test_launcher() {
	printf '\nmy-tm behind a spawn-and-wait launcher\n'
	if ! command -v clang >/dev/null 2>&1; then
		t_skip "my-tm behind a spawn-and-wait launcher" "needs clang"
		return 0
	fi
	_ln_d="$T_ROOT/launcher"; mkdir -p "$_ln_d"
	cat >"$_ln_d/launcher.c" <<'_EOF'
#include <errno.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
extern char **environ;
int main(int argc, char **argv) {
	pid_t pid; int st, rc;
	(void)argc;
	if (getuid() != (uid_t)MY_TM_RUN_UID) {
		fprintf(stderr, "runs only as uid %d\n", MY_TM_RUN_UID);
		return 77;
	}
	argv[0] = (char *)TARGET;
	rc = posix_spawn(&pid, TARGET, NULL, NULL, argv, environ);
	if (rc != 0) { fprintf(stderr, "posix_spawn: %s\n", strerror(rc)); return 71; }
	while (waitpid(pid, &st, 0) < 0)
		if (errno != EINTR) return 70;
	return WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
}
_EOF
	# shellcheck disable=SC2016  # writing a script: $@ belongs to the stub
	printf '#!/bin/dash\necho "$#" >"%s/ran.n"\nprintf "%%s\\n" "$@" >"%s/ran.args"\nexit 3\n' \
		"$_ln_d" "$_ln_d" >"$_ln_d/fake-my-tm"
	chmod 755 "$_ln_d/fake-my-tm"
	_ln_b="$_ln_d/as-me"; _ln_r="$_ln_d/as-root"; _ln_m="$_ln_d/my-tm"
	clang -O2 -Wall "-DTARGET=\"$_ln_d/fake-my-tm\"" "-DMY_TM_RUN_UID=$(id -u)" \
		-o "$_ln_b" "$_ln_d/launcher.c" >"$_ln_d/cc" 2>&1
	clang -O2 -Wall "-DTARGET=\"$_ln_d/fake-my-tm\"" "-DMY_TM_RUN_UID=0" \
		-o "$_ln_r" "$_ln_d/launcher.c" >>"$_ln_d/cc" 2>&1
	clang -O2 -Wall "-DTARGET=\"$T_MYTM\"" "-DMY_TM_RUN_UID=$(id -u)" \
		-o "$_ln_m" "$_ln_d/launcher.c" >>"$_ln_d/cc" 2>&1
	t_eq "the three test launchers build, without a warning" \
		"$([ -x "$_ln_b" ] && [ -x "$_ln_r" ] && [ -x "$_ln_m" ] && echo built) $(wc -c <"$_ln_d/cc" | tr -d ' ')" "built 0"

	"$_ln_b" --maintenance "a b" >/dev/null 2>&1; _ln_rc=$?
	t_eq "my-tm's arguments arrive intact, a space inside one too" \
		"$(tr '\n' '|' <"$_ln_d/ran.args" 2>/dev/null)" "--maintenance|a b|"
	t_eq "...and its exit status is the launcher's" "$_ln_rc" "3"
	rm -f "$_ln_d/ran.args" "$_ln_d/ran.n"
	"$_ln_b" >/dev/null 2>&1
	t_eq "no arguments: my-tm runs with none" "$(cat "$_ln_d/ran.n" 2>/dev/null)" "0"

	rm -f "$_ln_d/ran.args"
	_ln_rrc=$("$_ln_r" --maintenance >/dev/null 2>"$_ln_d/re"; echo $?)
	t_eq "built for root, it refuses this uid with 77 and runs nothing" \
		"$_ln_rrc $([ -f "$_ln_d/ran.args" ] && echo ran || echo idle)" "77 idle"

	t_eq "the real my-tm answers through it as it does directly" \
		"$("$_ln_m" --version 2>&1; echo "rc $?")" "$("$T_MYTM" --version 2>&1; echo "rc $?")"
	rm -rf "$_ln_d"
}

t_test_network_volume_of() {
	printf '\nWhat counts as a network volume\n'
	_ng_save="$MOUNT_TABLE_FILE"
	_ng_mnt="$T_ROOT/netmnt"; mkdir -p "$_ng_mnt/horse.sparsebundle" "$T_ROOT/netmntX"
	: >"$_ng_mnt/horse.sparsebundle/Info.plist"
	MOUNT_TABLE_FILE="$T_ROOT/mount.table"
	{
		printf '//me@ada/timeMachine on %s (smbfs, nodev, nosuid, mounted by me)\n' "$_ng_mnt"
		printf '/dev/disk5s2 on /Volumes/TimeMachine.Horse (apfs, local, nodev, journaled)\n'
		printf '/dev/disk7s1 on /Volumes/Backups of macado (apfs, local, nodev)\n'
		printf 'ada:/export on /Volumes/nfs share (nfs, nodev)\n'
	} >"$MOUNT_TABLE_FILE"

	t_eq "an SMB share is a network volume" \
		"$(path_on_network_volume "$_ng_mnt/horse.sparsebundle" && echo yes || echo no)" "yes"
	t_eq "an NFS mount with a space in its name too" \
		"$(path_on_network_volume "/Volumes/nfs share/a" && echo yes || echo no)" "yes"
	t_eq "a local APFS volume is not" \
		"$(path_on_network_volume /Volumes/TimeMachine.Horse && echo yes || echo no)" "no"
	t_eq "a sibling whose name merely starts the same is not" \
		"$(path_on_network_volume "$T_ROOT/netmntX/a" && echo yes || echo no)" "no"

	## nothing about a network volume stops a job from REACHING a location any
	## more -- the expensive case, a sparsebundle on a share, is refused at add
	printf 'netloc\t%s/horse.sparsebundle\t\n' "$_ng_mnt" >>"$T_ROOT/cache/locations.tsv"
	## the retired setting is named on purpose: a config that still says 0 must
	## not be able to stop a job, and saying nothing here would assert nothing
	## on a machine whose own config sets it to 1
	_ng_bg="$BACKGROUND_JOB"; BACKGROUND_JOB=1
	# shellcheck disable=SC2034  # deliberately dead: nothing reads it any more
	t_eq "a job reaches a location on a share like any other" \
		"$( ( JOBS_ACCESS_NETWORK_VOLUMES=0; loc_reachable netloc ) && echo reached || echo skipped)" "reached"
	BACKGROUND_JOB="$_ng_bg"

	grep -v '^netloc	' "$T_ROOT/cache/locations.tsv" >"$T_ROOT/cache/l.ng" &&
		mv "$T_ROOT/cache/l.ng" "$T_ROOT/cache/locations.tsv"
	rm -rf "$_ng_mnt" "$T_ROOT/netmntX" "$MOUNT_TABLE_FILE"
	MOUNT_TABLE_FILE="$_ng_save"
}

t_test_job_plist_streams() {
	printf '\nDaemon plists capture both output streams\n'
	_jt_bin="${MY_TM_BIN:-}"; _jt_log="${LOG_DIR_ROOT:-}"; _jt_ml="$MY_LOAD"
	MY_TM_BIN="/usr/local/sbin/my-tm"; LOG_DIR_ROOT="$T_ROOT/logs"; MY_LOAD=""
	_jt_f="$T_ROOT/job.plist"
	job_plist test.my-tm.job 86400s health >"$_jt_f"
	t_eq "the plist lints" "$(plutil -lint "$_jt_f" >/dev/null 2>&1 && echo ok)" "ok"
	t_eq "stdout is captured, as <label>.log" \
		"$(plutil -extract StandardOutPath raw -o - "$_jt_f" 2>/dev/null)" "$T_ROOT/logs/test.my-tm.job.log"
	t_eq "stderr is captured, as <label>.err" \
		"$(plutil -extract StandardErrorPath raw -o - "$_jt_f" 2>/dev/null)" "$T_ROOT/logs/test.my-tm.job.err"
	t_eq "the job runs the installed binary with its arguments" \
		"$(plutil -extract ProgramArguments.1 raw -o - "$_jt_f" 2>/dev/null)" "health"
	rm -f "$_jt_f"
	MY_TM_BIN="$_jt_bin"; LOG_DIR_ROOT="$_jt_log"; MY_LOAD="$_jt_ml"
}

## REGRESSION (sh/my-tm task V; ada 2026-12-14 18:39, load 47 on 18 cores, two
## my-rollout suites at once): the jobs started at once, beside whatever ran.
## Each now waits in my-load's CPU budget: its plist passes --cpu-budget, and
## my-tm becomes `my-load run --cores 0 --priority 9 "my-tm <args>" -- my-tm
## <args>`, the same pid under the launcher. The real failure case is ada's own
## my-load of 2026-12-17, whose tickets folder was mode 1770: `budget` said
## ERROR 048, rc 1 -- the job must then run at once, never not at all.
t_test_cpu_budget() {
	printf '\nThe jobs wait in my-load'"'"'s CPU budget\n'
	_cb_d="$T_ROOT/cpu-budget"; mkdir -p "$_cb_d"
	_cb_bin="${MY_TM_BIN:-}"; _cb_log="${LOG_DIR_ROOT:-}"; _cb_ml="$MY_LOAD"; _cb_prog="${JOB_PROGRAM:-}"
	MY_TM_BIN="/usr/local/sbin/my-tm"; LOG_DIR_ROOT="$T_ROOT/logs"
	JOB_PROGRAM="/Library/PrivilegedHelperTools/my-fda-my-tm"; MY_LOAD="$_cb_d/my-load"
	_cb_args() { plutil -convert json -o - "$1" | sed -n 's/.*"ProgramArguments":\(\[[^]]*\]\).*/\1/p'; }
	job_plist test.cpu.job 120s backup "two words" >"$_cb_d/j.plist"
	t_eq "with MY_LOAD, the launcher runs my-tm --cpu-budget, the job's arguments after it" \
		"$(_cb_args "$_cb_d/j.plist")" \
		'["\/Library\/PrivilegedHelperTools\/my-fda-my-tm","--cpu-budget","backup","two words"]'
	MY_LOAD=""
	job_plist test.cpu.job 120s backup "two words" >"$_cb_d/j.plist"
	t_eq "MY_LOAD \"\": no --cpu-budget" \
		"$(_cb_args "$_cb_d/j.plist")" \
		'["\/Library\/PrivilegedHelperTools\/my-fda-my-tm","backup","two words"]'
	MY_TM_BIN="$_cb_bin"; LOG_DIR_ROOT="$_cb_log"; MY_LOAD="$_cb_ml"; JOB_PROGRAM="$_cb_prog"

	## a my-load that records what it was asked; `run` exits 42 without
	## starting anything, so rc 42 proves my-tm became it (exec)
	cat >"$_cb_d/my-load" <<'_EOF'
#!/bin/dash
for a in "$@"; do printf '%s|' "$a"; done >>"${0%/*}/asked"
printf '\n' >>"${0%/*}/asked"
case "$1" in
	budget) [ -f "${0%/*}/broken" ] || { echo '{"room": 4}'; exit 0; }
	        echo "ERROR 048: run: /var/lib/mine/my-load/run is not the tickets' folder --install makes (a folder, mode 1777, its lock in it) -- run \`my-load --install\` as root" >&2
	        exit 1 ;;
	run) exit 42 ;;
esac
_EOF
	chmod 755 "$_cb_d/my-load"
	## hermetic: every state path inside the suite's root
	_cb_conf() {
		printf 'MY_LOAD="%s"\nLOG_DIR="%s"\nCACHE_DIR="%s"\nCACHE_DIR_USER="%s"\nMOUNT_ROOT="%s"\nJOBS_DIR="%s"\n' \
			"$1" "$_cb_d/log" "$T_ROOT/cache" "$T_ROOT/ucache" "$T_ROOT/mount" "$_cb_d" >"$_cb_d/conf"
	}
	_cb_conf "$_cb_d/my-load"
	_cb_self=$(abs_path "$T_MYTM")
	_cb_run() { MY_TM_CONFIG="$_cb_d/conf" dash "$T_MYTM" "$@"; }

	_cb_out=$(_cb_run --cpu-budget --maintenance "a b" 2>&1); _cb_rc=$?
	t_eq "the job becomes my-load run (its rc 42), nothing of its own printed" "$_cb_rc:$_cb_out" "42:"
	t_eq "asked: budget, then run --cores 0 --priority 9 \"my-tm <args>\" -- my-tm <args>" \
		"$(cat "$_cb_d/asked")" "budget|
run|--cores|0|--priority|9|$US --maintenance a b|--|$_cb_self|--maintenance|a b|"

	## the real case: ada's my-load answering ERROR 048
	: >"$_cb_d/asked"; : >"$_cb_d/broken"
	_cb_out=$(_cb_run --cpu-budget --version 2>"$_cb_d/err"); _cb_rc=$?
	t_eq "budget failing: the job runs at once (--version answered, rc 0)" \
		"$_cb_rc:$(printf '%s\n' "$_cb_out" | count_match "$US ")" "0:1"
	t_eq "and warns once, naming budget's rc and its last line" \
		"$(count_match "--cpu-budget: started at once, outside my-load's CPU budget -- \`$_cb_d/my-load budget\` rc 1: ERROR 048: run: /var/lib/mine/my-load/run is not the tickets' folder" <"$_cb_d/err")" "1"
	t_eq "and never asks run" "$(cat "$_cb_d/asked")" "budget|"

	## no my-load at that path at all
	_cb_conf "$_cb_d/nosuch"
	_cb_out=$(_cb_run --cpu-budget --version 2>"$_cb_d/err"); _cb_rc=$?
	t_eq "my-load missing: runs at once too" "$_cb_rc:$(printf '%s\n' "$_cb_out" | count_match "$US ")" "0:1"
	t_eq "warning with rc 127" "$(count_match "\`$_cb_d/nosuch budget\` rc 127: " <"$_cb_d/err")" "1"
	rm -rf "$_cb_d"
}

## REGRESSION: the three jobs --install writes carried no installer comment, so
## my-rollout could not tell whose they were -- it reported all three as
## nobody's and offered to adopt them into the LINKS, which would have given
## each of them a second owner. Every other tool that writes a job says so in
## that one line (my-warn, my-bb, my-acme-cert, my-appleRAID).
## Adversarial on the part that is easy to get wrong: the line carries a
## TIMESTAMP, so comparing bytes would call every run a change and restart all
## three jobs. The copy here is stamped with ANOTHER day's date -- and a copy
## with no stamp at all, which is what every machine has today, must still be
## written again.
t_test_job_says_who_installed_it() {
	printf '\nA job my-tm installs says who installed it\n'
	_js_bin="${MY_TM_BIN:-}"; _js_log="${LOG_DIR_ROOT:-}"; _js_dir="$JOBS_DIR"
	MY_TM_BIN="/usr/local/sbin/my-tm"; LOG_DIR_ROOT="$T_ROOT/logs"
	JOBS_DIR="$T_ROOT/ld"; mkdir "$JOBS_DIR"
	_js_f="$JOBS_DIR/test.my-tm.stamp.plist"

	job_plist test.my-tm.stamp 120s --maintenance >"$T_ROOT/js.plist"
	t_eq "ONE installer comment, right after the DOCTYPE" \
		"$(sed -n '3p' "$T_ROOT/js.plist" | cut -c1-17) $(grep -c '^<!-- installed by ' "$T_ROOT/js.plist")" \
		"<!-- installed by 1"
	t_eq "...naming this tool, which is what my-rollout reads as the owner" \
		"$(sed -n 's/^<!-- installed by \([^ ]*\) .*/\1/p' "$T_ROOT/js.plist")" "$US"
	t_eq "and the plist still lints" \
		"$(plutil -lint "$T_ROOT/js.plist" >/dev/null 2>&1 && echo ok)" "ok"

	sed 's/^\(<!-- installed by .*\), [0-9-]* [0-9:]* [-+][0-9]*:/\1, 1999-01-01 00:00 +0000:/' \
		"$T_ROOT/js.plist" >"$T_ROOT/js.aged"
	t_eq "a stamp from another day is not a change" \
		"$(same_plist "$T_ROOT/js.plist" "$T_ROOT/js.aged" && echo same || echo differs)" "same"
	grep -v '^<!-- installed by ' "$T_ROOT/js.plist" >"$T_ROOT/js.bare"
	t_eq "a copy with no stamp at all IS one (what every machine has today)" \
		"$(same_plist "$T_ROOT/js.plist" "$T_ROOT/js.bare" && echo same || echo differs)" "differs"

	## and write_job acts on that -- the second call must not touch launchctl
	rm -f "$_js_f"
	: >"$(t_calls)"
	write_job test.my-tm.stamp 120s --maintenance >/dev/null 2>&1
	t_eq "the first write installs it 0644 and loads it" \
		"$(count_match launchctl <"$(t_calls)") $(stat -f '%Lp' "$_js_f" 2>/dev/null)" "2 644"
	: >"$(t_calls)"
	write_job test.my-tm.stamp 120s --maintenance >/dev/null 2>&1
	t_eq "the second changes nothing and does NOT restart the job" \
		"$(count_match launchctl <"$(t_calls)")" "0"
	: >"$(t_calls)"
	write_job test.my-tm.stamp 300s --maintenance >/dev/null 2>&1
	t_eq "a real change installs and reloads it" \
		"$(count_match launchctl <"$(t_calls)")" "2"

	MY_TM_BIN="$_js_bin"; LOG_DIR_ROOT="$_js_log"; JOBS_DIR="$_js_dir"
	rm -rf "$T_ROOT/ld" "$T_ROOT/js.plist" "$T_ROOT/js.aged" "$T_ROOT/js.bare"
}

t_test_install_logs() {
	printf '\nDaemon logs follow LOG_DIR\n'
	_il=$(sed -n '/^cmd_install() {$/,/^}$/p' "$T_MYTM")
	# shellcheck disable=SC2016  # the literal source text is matched, not a variable
	t_eq "the daemons log where the config says" \
		"$(printf '%s\n' "$_il" | count_match 'LOG_DIR_ROOT="$LOG_DIR"')" "1"
	t_eq "and nowhere hard-coded" \
		"$(printf '%s\n' "$_il" | count_match '/var/log/my-tm')" "0"
}

t_test_runs_without_home() {
	printf '\nA daemon environment without HOME\n'
	_nh_err="$T_ROOT/nohome.err"
	env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin "$T_MYTM" --version >/dev/null 2>"$_nh_err"
	_nh_rc=$?
	t_eq "the script runs with no HOME at all" "$_nh_rc" "0"
	t_eq "and nothing is reported unbound" \
		"$(count_match 'unbound variable' < "$_nh_err")" "0"
	rm -f "$_nh_err"
}

## --install owns its own tree, and $MOUNT_ROOT sits inside it with read-only
## snapshot mounts under it. A `chown -R` there fails once per file in every
## mounted snapshot and walks a whole backup doing it -- seen on horse,
## thousands of "Read-only file system" lines in a rollout log. Adversarial:
## the boundary is checked BOTH ways -- the tree is covered, and the mounts
## are not entered -- because a prune that pruned everything would also
## produce no errors.
t_test_install_never_walks_mounts() {
	printf '\nThe install owns its tree without descending into the mounts\n'
	_iw_body=$(sed -n '/^cmd_install() {$/,/^}$/p' "$T_MYTM")
	## count_match is a LITERAL substring (awk index), not a regex: the
	## first version of this asked for 'chown -R .*CACHE_DIR' and so could
	## never match anything. Caught by neutering the fix and watching it
	## pass anyway.
	t_eq "no chown -R anywhere in the install" \
		"$(printf '%s\n' "$_iw_body" | count_match 'chown -R')" "0"
	# shellcheck disable=SC2016  # a search pattern; awk -v unescapes the \$
	t_eq "the mount root is pruned instead" \
		"$(printf '%s\n' "$_iw_body" | count_match 'path "\$MOUNT_ROOT" -prune')" "1"

	## and the expression really does that, on a tree shaped like the real one
	_iw=$(tmp_dir mountwalk) || return 1
	mkdir -p -- "$_iw/index" "$_iw/mount/.mnt/horse/2026" "$_iw/other"
	touch "$_iw/a" "$_iw/index/b" "$_iw/mount/.mnt/horse/2026/deep"
	_iw_hit=$(find "$_iw" -path "$_iw/mount" -prune -o -print)
	t_eq "the tree my-tm writes is covered" \
		"$(printf '%s\n' "$_iw_hit" | count_match 'index/b')" "1"
	t_eq "(and so is the rest of it)" \
		"$(printf '%s\n' "$_iw_hit" | count_match 'other')" "1"
	t_eq "nothing under the mount root is touched" \
		"$(printf '%s\n' "$_iw_hit" | count_match 'mount/')" "0"
	rm -rf "$_iw"
	return 0
}

t_test_install_builds_no_tree() {
	printf '\n--install leaves the tree to the maintenance job\n'
	_ib=$(sed -n '/^cmd_install() {$/,/^}$/p' "$T_MYTM")
	t_eq "the function body was found" \
		"$([ -n "$_ib" ] && echo found)" "found"
	t_eq "it does not build the tree" \
		"$(printf '%s\n' "$_ib" | grep -v '^[[:space:]]*#' | count_match 'tm_refresh')" "0"
	t_eq "it still writes the /tm README" \
		"$(printf '%s\n' "$_ib" | grep -v '^[[:space:]]*#' | count_match 'tm_write_readme')" "1"

	## /tm/README has ONE writer, --install. That holds only because its text
	## names $FIRMLINK: were it built from tm_root, it would name $MOUNT_ROOT
	## until the reboot that creates the firmlink, and need rewriting after.
	_rb=$(sed -n '/^tm_refresh() {$/,/^}$/p' "$T_MYTM")
	t_eq "refresh does not rewrite the README" \
		"$(printf '%s\n' "$_rb" | grep -v '^[[:space:]]*#' | count_match 'tm_write_readme')" "0"
	## Adversarial: a firmlink that does NOT exist yet -- the state --install
	## writes in. A real /tm on the machine running the suite would let a
	## tm_root-based README pass too, and prove nothing.
	_fl_save="$FIRMLINK"; FIRMLINK="$T_ROOT/firmlink-not-created-yet"
	need_dir "$MOUNT_ROOT"
	tm_write_readme
	t_eq "the README names the firmlink before it exists" \
		"$(count_match "$FIRMLINK/<location>/<snapshot>" < "$MOUNT_ROOT/README")" "1"
	t_eq "and never the mount root" \
		"$(count_match "$MOUNT_ROOT/<location>" < "$MOUNT_ROOT/README")" "0"
	FIRMLINK="$_fl_save"
	## fixed-string matches: the text looked for is the SOURCE, with its '$'
	# shellcheck disable=SC2016  # the literal source text is matched, not a variable
	t_eq "the plan says who builds the tree" \
		"$(printf '%s\n' "$_ib" | count_match 'tree:       built by $MAINT_JOB on its first run, not here')" "1"
	# shellcheck disable=SC2016  # the literal source text is matched, not a variable
	t_eq "and the user is told how to build it now" \
		"$(printf '%s\n' "$_ib" | count_match 'to build it now: $US refresh')" "1"
}

t_test_lsof_never_answers() {
	printf '\nA wedged lsof must not stop the sweep\n'
	_lt_save="$LSOF_TIMEOUT"; LSOF_TIMEOUT=2
	_lt_stub="$(t_stub_dir)/lsof"
	_lt_in="$T_ROOT/mnt-a
$T_ROOT/mnt-b"

	## an lsof that hangs far longer than the bound
	printf '#!/bin/sh\nsleep 30\n' >"$_lt_stub"
	chmod 0755 "$_lt_stub"

	_lt_t0=$(now_epoch)
	_lt_out=$(printf '%s\n' "$_lt_in" | busy_mounts 2>"$T_ROOT/busy.err")
	_lt_el=$(( $(now_epoch) - _lt_t0 ))

	t_eq "it gives up instead of waiting for ever" \
		"$([ "$_lt_el" -le 8 ] && echo bounded || echo "waited ${_lt_el}s")" "bounded"
	## failing SAFE is the whole point: a mount that might be in use is left
	## alone, never released on a guess
	t_eq "and calls every candidate busy, so nothing is released" \
		"$(printf '%s\n' "$_lt_out" | count_lines)" "2"
	t_match "the reason is stated, not swallowed" \
		"$(cat "$T_ROOT/busy.err")" "did not answer"

	## and a healthy lsof still gets its real answer through
	{
		printf '#!/bin/sh\n'
		printf 'echo "COMMAND PID USER FD TYPE DEVICE SIZE NODE NAME"\n'
		printf 'echo "vim 1 me 3r REG 1,2 10 20 %s/mnt-a"\n' "$T_ROOT"
	} >"$_lt_stub"
	chmod 0755 "$_lt_stub"
	_lt_ok=$(printf '%s\n' "$_lt_in" | busy_mounts 2>/dev/null)
	t_eq "a healthy lsof still reports only the busy one" \
		"$_lt_ok" "$T_ROOT/mnt-a"

	rm -f "$_lt_stub" "$T_ROOT/busy.err"
	LSOF_TIMEOUT="$_lt_save"
}

t_test_attach_progress() {
	printf '\nA slow attach reports elapsed time, without corrupting the path\n'
	_ap_img="$T_ROOT/slow.sparsebundle"
	mkdir -p "$_ap_img"
	_ap_stub="$(t_stub_dir)/hdiutil"

	## a stub that outlasts ATTACH_QUIET, then answers like the real thing
	{
		printf '#!/bin/sh\n'
		# shellcheck disable=SC2016  # writing a script: $1 is the STUB's argument
		printf 'if [ "$1" = "info" ]; then exit 0; fi\n'
		printf 'sleep 3\n'
		printf '%s\n' 'cat <<XEOF'
		printf '<?xml version="1.0" encoding="UTF-8"?>\n'
		printf '<plist version="1.0"><dict><key>system-entities</key><array><dict>\n'
		printf '<key>mount-point</key><string>/Volumes/SlowOne</string>\n'
		printf '</dict></array></dict></plist>\n'
		printf 'XEOF\n'
		printf 'exit 0\n'
	} >"$_ap_stub"
	chmod 0755 "$_ap_stub"

	_ap_err="$T_ROOT/attach.err"
	_ap_val=$( ( ATTACH_QUIET="1s"; ATTACH_POLL="1s"
	             image_attach "$_ap_img" ) 2>"$_ap_err")

	t_eq "the captured value is the mountpoint and nothing else" \
		"$_ap_val" "/Volumes/SlowOne"
	t_match "the wait is announced once it is slow" \
		"$(cat "$_ap_err")" "this can take minutes"
	t_match "and the finish reports how long it took" \
		"$(cat "$_ap_err")" "attached slow.sparsebundle after"
	t_eq "every progress line went to stderr" \
		"$(printf '%s' "$_ap_val" | count_match 'attaching')" "0"

	## a fast attach says nothing at all -- no noise for a local image
	{
		printf '#!/bin/sh\n'
		# shellcheck disable=SC2016  # writing a script: $1 is the STUB's argument
		printf 'if [ "$1" = "info" ]; then exit 0; fi\n'
		printf '%s\n' 'cat <<XEOF'
		printf '<?xml version="1.0" encoding="UTF-8"?>\n'
		printf '<plist version="1.0"><dict><key>system-entities</key><array><dict>\n'
		printf '<key>mount-point</key><string>/Volumes/FastOne</string>\n'
		printf '</dict></array></dict></plist>\n'
		printf 'XEOF\n'
		printf 'exit 0\n'
	} >"$_ap_stub"
	chmod 0755 "$_ap_stub"

	_ap_img2="$T_ROOT/fast.sparsebundle"; mkdir -p "$_ap_img2"
	_ap_val2=$(image_attach "$_ap_img2" 2>"$T_ROOT/attach2.err")
	t_eq "a fast attach still yields the path" "$_ap_val2" "/Volumes/FastOne"
	t_eq "and says nothing about waiting" \
		"$(count_match 'attaching' < "$T_ROOT/attach2.err")" "0"

	rm -f "$_ap_stub" "$_ap_err" "$T_ROOT/attach2.err"
	rm -rf "$_ap_img" "$_ap_img2"
}

t_test_config_search_order() {
	printf '\nConfig search order\n'
	_cso_s="$SITE_CONF"; _cso_h="$HOME"
	_cso_f="$T_ROOT/cso-farm"; _cso_g="$T_ROOT/cso-global"
	SITE_CONF="$T_ROOT/cso-site.conf"; HOME="$T_ROOT/cso-home"
	mkdir "$_cso_f" "$HOME"
	printf 'CONFIG_SEARCH_DIR="%s"\nCONFIG_OFFER_DIR="%s"\n' "$_cso_f" "$_cso_g" >"$SITE_CONF"
	read_site

	## the paths the user is TOLD about are the paths that were searched --
	## naming one hand-picked location is what sent people to the wrong file
	t_eq "the site's search directory first, both spellings, then ~, /etc, /usr/local/etc" \
		"$(config_search_paths | tr '\n' ' ')" \
		"$_cso_f/my-tm.conf $_cso_f/my-tm $HOME/.my-tm.conf /etc/my-tm.conf /usr/local/etc/my-tm.conf "

	## REGRESSION: the list offered the bare name, but the loader walked its
	## own directory list and only ever tried my-tm.conf.
	## Adversarial: the bare name is the ONLY config there is.
	printf 'ID_LEN=6\n' >"$_cso_f/my-tm"
	t_eq "a config under the bare name is actually loaded" \
		"$(config_search_first | tail -n 1)" "$_cso_f/my-tm"
	rm -f "$_cso_f/my-tm"

	## What a user with no config is TOLD to do. Ordered by how often each
	## place is the right answer -- site, then system, then user -- which is
	## deliberately NOT the search order, so it is never described as one.
	t_eq "the site's offer directory first, then the system one, then the user's" \
		"$(config_offer_paths | tr '\n' ' ')" "$_cso_g/my-tm.conf /etc/my-tm.conf $HOME/.my-tm.conf "

	## REGRESSION-GUARD: the offer must never name a file my-tm would not read:
	## each offered path is searched, or is the site's offer directory while its
	## search directory is searched. The search directory itself, a directory
	## another tool builds, is never offered. With the site file, with an offer
	## directory alone, and with none.
	_cso_bad=""
	for _cso_with in site offer-only none; do
		[ "$_cso_with" = offer-only ] && printf 'CONFIG_OFFER_DIR="%s"\n' "$_cso_g" >"$SITE_CONF"
		[ "$_cso_with" = none ] && rm -f "$SITE_CONF"
		read_site
		while IFS= read -r _cso_p; do
			case "$_cso_p" in
				"$_cso_f/"*) _cso_bad="$_cso_bad $_cso_with:$_cso_p(the search directory)" ;;
				"$_cso_g/my-tm.conf")
					config_search_paths | grep -qxF "$_cso_f/my-tm.conf" || _cso_bad="$_cso_bad $_cso_with:$_cso_p" ;;
				*)	config_search_paths | grep -qxF -- "$_cso_p" || _cso_bad="$_cso_bad $_cso_with:$_cso_p" ;;
			esac
		done <<_EOF
$(config_offer_paths)
_EOF
	done
	t_eq "every offered path is one a plain run reaches" "${_cso_bad:-none}" "none"

	rm -rf "$_cso_f" "$HOME" "$SITE_CONF"
	SITE_CONF="$_cso_s"; HOME="$_cso_h"; read_site
}

## What happens to the disk when the backup was NOT ours. Adversarial: on horse
## `my-tm backup start` met "a backup was already running" and ejected the disk
## anyway, cutting Time Machine's run off. And the lookup for the volume's
## location must CONSUME locations_all: an early exit closed the pipe and the
## producer took a SIGPIPE ("write error: Broken pipe").
## Resolving the destination when it is NOT mounted. Adversarial: on horse the
## disk was unmounted when backup start ran, tmutil printed no "Mount Point",
## backup_volume resolved to nothing, and POST_BACKUP then did nothing at all --
## silently, because that line was only shown under -V.
## Reporting what Time Machine actually did. Adversarial: on horse
## `tmutil startbackup --block` exited 0, my-tm printed "backup finished", and
## Time Machine had recorded RESULT 704 and written no snapshot -- the run left
## .inprogress leftovers that its structure check rejects.
## my-tm's own tree must stay out of the backups. Adversarial: on horse
## backupd walked /var/lib/mine/my-tm/mount while the maintenance job rewrote it
## underneath, and nothing had ever excluded it -- the mount root can also hold a
## MOUNTED snapshot, which is the whole backup copied back into the backup.
t_test_cache_excluded() {
	printf '\nmy-tm'"'"'s own tree is excluded from Time Machine\n'
	rm -f "$T_ROOT/tm.excluded"
	_ce=$(cmd_health store 2>&1)
	t_eq "health warns while the cache dir is included" \
		"$(printf '%s\n' "$_ce" | count_match 'is NOT excluded from Time Machine')" "1"

	printf '%s\n' "$CACHE_DIR" >"$T_ROOT/tm.excluded"
	_ce=$(cmd_health store 2>&1)
	t_eq "and says nothing once it is excluded" \
		"$(printf '%s\n' "$_ce" | count_match 'is NOT excluded from Time Machine')" "0"
	rm -f "$T_ROOT/tm.excluded"

	## --install: named in the plan, and done in the run. The suite never runs a
	## real --install (it writes LaunchDaemons), so the call itself is checked
	## over the source.
	## t_setup clears CONFIG_SOURCED (loc_param re-reads it), and --install
	## refuses without a config -- give it one for this call only
	: >"$T_ROOT/ce.conf"
	# shellcheck disable=SC2030  # local to the subshell on purpose: it must not leak
	_ce_plan=$( ( is_root() { return 0; }; CONFIG_SOURCED=" $T_ROOT/ce.conf"; cmd_install ) 2>&1 )
	rm -f "$T_ROOT/ce.conf"
	t_match "the install plan names the exclusion" "$_ce_plan" "exclude:"
	if [ -r "$T_MYTM" ]; then
		t_eq "and --install runs tmutil addexclusion" \
			"$(awk '/^cmd_install\(\) \{/, /^\}/ { if (/tmutil addexclusion -p "\$CACHE_DIR"/) n++ } END { print n + 0 }' "$T_MYTM")" "1"
		t_eq "while --uninstall removes it again" \
			"$(awk '/^cmd_uninstall\(\) \{/, /^\}/ { if (/tmutil removeexclusion -p "\$CACHE_DIR"/) n++ } END { print n + 0 }' "$T_MYTM")" "1"
	else
		t_skip "--install excludes the cache dir" "not a readable checkout"
	fi
	return 0
}

## my-network-change calls `trigger` on every network change at home and
## leaves the once-a-day limit to my-tm: a backup finished 1 h ago starts none,
## one 25 h ago does.
t_test_trigger_once_a_day() {
	printf '\ntrigger asks for no backup while the last one is younger than TRIGGER_MIN_AGE\n'
	_to_jd="$T_ROOT/to-jobs"; _to_rec="$T_ROOT/to-last"
	mkdir -p "$_to_jd"; : >"$_to_jd/$BACKUP_JOB.plist"
	t_to_run() {                # <TRIGGER_MIN_AGE> -> output; calls.log holds the kickstarts
		: >"$(t_calls)"
		( JOBS_DIR="$_to_jd"; LAST_BACKUP_RECORD="$_to_rec"; TRIGGER_MIN_AGE="$1"
		  cmd_trigger ) 2>&1
		printf 'rc %s\n' "$?"
	}
	t_to_kick() { count_match "launchctl kickstart system/$BACKUP_JOB" <"$(t_calls)"; }

	_to_ep=$(( $(now_epoch) - 3600 ))
	printf '%s\n' "$_to_ep" >"$_to_rec.timemachine"
	_to_o=$(t_to_run 1d)
	t_eq "a backup 1 h ago: no kickstart" "$(t_to_kick)" "0"
	t_match "and exit 0" "$_to_o" "^rc 0$"
	t_match "it says so with the time of that backup" "$_to_o" \
		"no backup asked of $BACKUP_JOB: the last one finished $(ts_display "$(epoch_to_ts "$_to_ep")"), 1h ago \[TRIGGER_MIN_AGE=1d\]"

	printf '%s\n' "$(( $(now_epoch) - 25 * 3600 ))" >"$_to_rec.timemachine"
	_to_o=$(t_to_run 1d)
	t_eq "a backup 25 h ago: kickstart" "$(t_to_kick)" "1"
	t_match "and names the last one's age" "$_to_o" "asked $BACKUP_JOB to run a backup now; last one finished .*, 1d ago"

	printf '%s\n' "$(( $(now_epoch) - 3600 ))" >"$_to_rec.timemachine"
	t_to_run 0 >/dev/null
	t_eq "TRIGGER_MIN_AGE 0: no limit" "$(t_to_kick)" "1"

	rm -f "$_to_rec.timemachine"
	_to_o=$(t_to_run 1d)
	t_eq "no backup recorded: kickstart" "$(t_to_kick)" "1"
	t_match "and says none is recorded" "$_to_o" "no finished backup recorded"

	printf 'garbage\n' >"$_to_rec.timemachine"
	t_to_run 1d >/dev/null
	t_eq "an unreadable record counts as none" "$(t_to_kick)" "1"

	_to_o=$(t_to_run soon)
	t_eq "an unparsable TRIGGER_MIN_AGE is an error, not a kickstart" \
		"$(t_to_kick) $(printf '%s\n' "$_to_o" | count_match "TRIGGER_MIN_AGE is 'soon'")" "0 1"

	rm -f "$_to_rec.timemachine" "$_to_jd/$BACKUP_JOB.plist"; rmdir "$_to_jd"
}

# shellcheck disable=SC2031  # its own subshells set these on purpose
t_test_backup_result() {
	printf '\nThe recorded Time Machine result decides\n'
	_tr_save="$TM_PREFS_PLIST"; _tr_v="$BACKUP_VOLUME"; _tr_p="$POST_BACKUP_DEFAULT"
	_tr_plist="$T_ROOT/tm.plist"
	t_tm_plist() {
		{
			printf '<?xml version="1.0" encoding="UTF-8"?>\n'
			printf '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
			printf '<plist version="1.0"><dict><key>Destinations</key><array>\n'
			printf '<dict><key>DestinationID</key><string>OTHER-ID</string><key>RESULT</key><integer>0</integer></dict>\n'
			printf '<dict><key>DestinationID</key><string>11111111-2222-3333-4444-555555555555</string><key>RESULT</key><integer>%s</integer></dict>\n' "$1"
			printf '</array></dict></plist>\n'
		} >"$_tr_plist"
	}
	TM_PREFS_PLIST="$_tr_plist"

	t_tm_plist 704
	t_eq "the result is read for the matching destination, not the first one" \
		"$(tm_result_for 11111111-2222-3333-4444-555555555555)" "704"
	t_eq "and for the other one" "$(tm_result_for OTHER-ID)" "0"
	if tm_result_for NO-SUCH-ID >/dev/null 2>&1; then
		t_bad "an unknown destination must not resolve" ""
	else
		t_ok "an unknown destination does not resolve"
	fi
	t_eq "the stub's destination id is found by volume name" \
		"$(backup_destination_id store)" "11111111-2222-3333-4444-555555555555"

	## a run tmutil calls success, which Time Machine recorded as a failure
	# shellcheck disable=SC2030  # the settings are meant to stay in the subshell
	( is_root() { return 0; }
	  LOCKFILE="$T_ROOT/tr.lock"; BACKUP_VOLUME="store"; unset BACKUP_VOLUME_RESOLVED
	  LAST_BACKUP_RECORD="$T_ROOT/tr-last"
	  POST_BACKUP_DEFAULT="none"; NOTIFY_BEGIN=0; NOTIFY_END=0
	  cmd_backup start ) >"$T_ROOT/tr.out" 2>&1
	_tr_o=$(cat "$T_ROOT/tr.out")
	t_match "a recorded failure is reported as one" "$_tr_o" "recorded a FAILURE"
	t_match "with both raw values beside it" "$_tr_o" "rc 0, Time Machine RESULT 704"
	t_eq "and never as finished" "$(printf '%s\n' "$_tr_o" | count_match 'backup finished')" "0"
	t_eq "nor recorded as the last backup, which trigger reads" \
		"$(ls "$T_ROOT/tr-last.timemachine" 2>/dev/null)" ""

	## the same run, recorded as a success
	t_tm_plist 0
	( is_root() { return 0; }
	  LOCKFILE="$T_ROOT/tr.lock"; BACKUP_VOLUME="store"; unset BACKUP_VOLUME_RESOLVED
	  LAST_BACKUP_RECORD="$T_ROOT/tr-last"
	  POST_BACKUP_DEFAULT="none"; NOTIFY_BEGIN=0; NOTIFY_END=0
	  cmd_backup start ) >"$T_ROOT/tr.out" 2>&1
	_tr_o=$(cat "$T_ROOT/tr.out")
	t_match "RESULT 0 is a finished backup" "$_tr_o" "backup finished"
	t_match "and says so with the raw values" "$_tr_o" "rc 0, Time Machine RESULT 0"
	_tr_ep=$(cat "$T_ROOT/tr-last.timemachine" 2>/dev/null)
	t_eq "and records when it finished, for trigger" \
		"$([ $(( $(now_epoch) - ${_tr_ep:-0} )) -lt 60 ] && echo recent)" "recent"
	rm -f "$T_ROOT/tr-last.timemachine"

	## leftovers are named, since they are what the store is refused for
	_tr_vd="$VOLUMES_DIR"; VOLUMES_DIR="$T_ROOT/vols"
	mkdir -p "$VOLUMES_DIR/store/2026-09-16-010719.inprogress"
	t_eq "an interrupted leftover is named" \
		"$(backup_leftovers_hint store 2>&1 | count_match 'interrupted leftover')" "1"
	rmdir "$VOLUMES_DIR/store/2026-09-16-010719.inprogress"
	t_eq "and a clean store says nothing" \
		"$(backup_leftovers_hint store 2>&1 | count_match 'interrupted leftover')" "0"
	VOLUMES_DIR="$_tr_vd"

	rm -f "$T_ROOT/tr.lock" "$T_ROOT/tr.out" "$_tr_plist"
	TM_PREFS_PLIST="$_tr_save"; BACKUP_VOLUME="$_tr_v"; POST_BACKUP_DEFAULT="$_tr_p"
	unset BACKUP_VOLUME_RESOLVED
	return 0
}

# shellcheck disable=SC2031  # a neighbouring test sets these inside its own subshell
t_test_backup_volume_unmounted() {
	printf '\nThe backup destination resolves while unmounted\n'
	_bu_v="$BACKUP_VOLUME"; _bu_p="$POST_BACKUP_DEFAULT"
	_bu_stub="$(t_stub_dir)/tmutil"; cp -p "$_bu_stub" "$T_ROOT/tmutil.bu"

	## one destination, no Mount Point line: exactly horse's case
	# shellcheck disable=SC2016  # writing a script: its $1 and $@ are the stub's own
	{
		printf '#!/bin/sh\n'
		printf 'if [ "$1" = "destinationinfo" ]; then\n'
		printf '\tprintf "====\\nName          : TimeMachine.Horse\\nKind          : Local\\nID            : 1111\\n"\n'
		printf '\texit 0\n'
		printf 'fi\n'
		printf 'exec "%s" "$@"\n' "$T_ROOT/tmutil.bu"
	} >"$_bu_stub"
	chmod 0755 "$_bu_stub"
	BACKUP_VOLUME=""; unset BACKUP_VOLUME_RESOLVED
	t_eq "an unmounted destination resolves by its name" "$(backup_volume)" "TimeMachine.Horse"

	## and POST_BACKUP then acts on it
	: >"$(t_calls)"
	POST_BACKUP_DEFAULT="eject"; unset BACKUP_VOLUME_RESOLVED
	do_post_backup >/dev/null 2>&1
	t_eq "so POST_BACKUP acts on it" \
		"$(count_match 'diskutil eject /Volumes/TimeMachine.Horse' < "$(t_calls)")" "1"

	## no destination at all: say so, do not fall silent
	# shellcheck disable=SC2016  # same
	{
		printf '#!/bin/sh\n'
		printf 'if [ "$1" = "destinationinfo" ]; then printf "No destinations configured.\\n"; exit 0; fi\n'
		printf 'exec "%s" "$@"\n' "$T_ROOT/tmutil.bu"
	} >"$_bu_stub"
	chmod 0755 "$_bu_stub"
	unset BACKUP_VOLUME_RESOLVED
	_bu_err=$( do_post_backup 2>&1 >/dev/null )
	t_match "with no destination at all it says so" "$_bu_err" "POST_BACKUP did nothing"

	mv -f "$T_ROOT/tmutil.bu" "$_bu_stub"
	BACKUP_VOLUME="$_bu_v"; POST_BACKUP_DEFAULT="$_bu_p"; unset BACKUP_VOLUME_RESOLVED
	return 0
}

# shellcheck disable=SC2031  # its own subshell sets these on purpose; cmd_backup's EXIT trap needs one
t_test_backup_already_running() {
	printf '\nA backup already running is left alone\n'
	_br_v="$BACKUP_VOLUME"; _br_p="$POST_BACKUP_DEFAULT"
	_br_stub="$(t_stub_dir)/tmutil"; cp -p "$_br_stub" "$T_ROOT/tmutil.br"
	# shellcheck disable=SC2016  # writing a script: its $1 and $@ are the stub's own
	{
		printf '#!/bin/sh\n'
		printf 'if [ "$1" = "startbackup" ]; then printf "tmutil: Backup already in progress.\\n" >&2; exit 3; fi\n'
		printf 'exec "%s" "$@"\n' "$T_ROOT/tmutil.br"
	} >"$_br_stub"
	chmod 0755 "$_br_stub"
	: >"$(t_calls)"
	# shellcheck disable=SC2030  # the settings are meant to stay in the subshell
	( is_root() { return 0; }
	  LOCKFILE="$T_ROOT/br.lock"; BACKUP_VOLUME="store"; unset BACKUP_VOLUME_RESOLVED
	  POST_BACKUP_DEFAULT="eject"; NOTIFY_BEGIN=0; NOTIFY_END=0
	  cmd_backup start ) >"$T_ROOT/br.out" 2>&1
	t_eq "a backup already running is not ejected" \
		"$(count_match 'diskutil eject' < "$(t_calls)")" "0"
	t_eq "and not unmounted either" \
		"$(count_match 'diskutil unmountDisk' < "$(t_calls)")" "0"
	t_match "and my-tm says why" "$(cat "$T_ROOT/br.out")" "does not end a backup my-tm did not start"
	mv -f "$T_ROOT/tmutil.br" "$_br_stub"

	## No reader of locations_all may end its awk early: loc_line says why
	## ("awk must CONSUME the whole pipe here"), and on horse an early exit
	## made the producer take a SIGPIPE -- "printf: write error: Broken pipe"
	## during backup. Reproducing that needs the real timing, so this is a
	## check of the SOURCE, not of a run.
	if [ -r "$T_MYTM" ]; then
		t_eq "no reader of locations_all ends its awk early" \
			"$(awk '/locations_all \| awk/, /\)|;/ { if (/exit/) n++ } END { print n + 0 }' "$T_MYTM")" "0"
	else
		t_skip "no reader of locations_all ends its awk early" "not a readable checkout"
	fi

	rm -f "$T_ROOT/br.lock" "$T_ROOT/br.out"
	BACKUP_VOLUME="$_br_v"; POST_BACKUP_DEFAULT="$_br_p"; unset BACKUP_VOLUME_RESOLVED
	return 0
}

# shellcheck disable=SC2031  # another test changes these settings only inside its own subshell
## A backup SET is a named thing my-tm runs, parks and can wrap commands
## around. Adversarial: the scope chain is default -> engine -> set, and the
## easy bug is the middle one -- an engine value that the set does not
## override must still beat the default, and a set value must beat both.
t_test_backup_sets() {
	printf '\nBackup sets: the scope chain, the names, the jobs\n'
	_bs_save_c="$CONFIG_SOURCED"; _bs_save_s="$BACKUP_SETS"
	_bs_conf="$T_ROOT/sets.conf"
	cat >"$_bs_conf" <<-'_EOF'
	set_backup_parameters() {
		case "$1" in
			timemachine) PRE_BACKUP_CMD="engine-pre" ;;
			nightly)     BACKUP_SCHEDULE="03:00"; POST_BACKUP_CMD="set-post" ;;
			weekly)      BACKUP_SCHEDULE="" ;;
		esac
	}
	_EOF
	CONFIG_SOURCED=" $_bs_conf"; BACKUP_SETS="nightly weekly"

	t_eq "timemachine is always a set" \
		"$(backup_sets_all | tr '\n' ' ')" "timemachine nightly weekly "
	t_eq "a set's own value wins" "$(backup_param nightly POST_BACKUP_CMD)" "set-post"
	t_eq "its engine's value reaches a set that does not set it" \
		"$(backup_param nightly PRE_BACKUP_CMD)" "engine-pre"
	t_eq "and the default reaches a set neither names" \
		"$(backup_param weekly POST_BACKUP_CMD)" "$POST_BACKUP_CMD_DEFAULT"
	t_eq "every set runs an engine, timemachine unless it says otherwise" \
		"$(backup_engine_of nightly)" "timemachine"

	## the jobs: one per set WITH a schedule, and the Time Machine set keeps
	## the label every installed machine already has
	t_eq "the Time Machine set keeps its label" "$(backup_job_label timemachine)" "$BACKUP_JOB"
	t_eq "another set gets one of its own" "$(backup_job_label nightly)" "$BACKUP_JOB.nightly"
	t_eq "a set with no schedule gets no job" \
		"$(backup_jobs_all | tr '\n' ' ')" "$BACKUP_JOB $BACKUP_JOB.nightly "

	## the boundary: both ways a config can make the key space ambiguous
	BACKUP_SETS="timemachine"
	t_match "a set named after an engine is refused" \
		"$( ( backup_sets_all ) 2>&1 )" "named after an engine"
	BACKUP_SETS="nightly"
	t_match "and a set nobody configured is refused" \
		"$( ( backup_set_resolve nosuchset ) 2>&1 )" "no backup set 'nosuchset'"
	t_eq "no set named means the Time Machine one" "$(backup_set_resolve)" "timemachine"
	cat >"$_bs_conf" <<-'_EOF'
	set_backup_parameters() {
		case "$1" in
			nightly) BACKUP_ENGINE="rsync" ;;
		esac
	}
	_EOF
	t_match "an engine my-tm cannot run is refused" \
		"$( ( backup_engine_of nightly ) 2>&1 )" "my-tm runs:"

	## the hooks are command LINES, and one that fails does not take the
	## backup with it
	t_eq "a hook runs" "$(backup_run_cmd PRE 'printf ran' 2>/dev/null | tail -n 1)" "ran"
	t_eq "an empty hook runs nothing" "$(backup_run_cmd PRE '' 2>&1 | count_lines)" "0"
	t_match "a hook that fails is reported" "$( ( backup_run_cmd PRE 'exit 7' ) 2>&1 )" "exited 7"
	t_eq "(and the backup goes on)" "$( ( backup_run_cmd PRE 'exit 7' ) >/dev/null 2>&1; echo $?)" "0"

	## The four renamed keys were read under their new name with a warning
	## while the machines were migrated; since 2026-11-04 they are REFUSED
	## like every other old name, because the alternative to translating is
	## not silence -- a config key this tool does not read would change what
	## the backups keep without saying so. Adversarial: the refusal must name
	## the key AND what to use instead, or it sends the reader looking.
	## Run as a real process: config_refuse_old_names ends in err, which exits.
	## The command is --completion, not status: status auto-discovers this Mac's
	## real backup disks -- detection is always on by design -- so on a machine
	## with one attached it scans it, and mounts or attaches it first when the
	## eject policy has put it away. That is minutes inside a test suite. Both
	## commands reach the refusal; only one of them touches a disk.
	for _bs_k in BACKUP_SCHEDULE:BACKUP_SCHEDULE_DEFAULT LOCAL_SNAP_INTERVAL:FS_SNAP_INTERVAL \
	             LOCAL_SNAP_KEEP_H:FS_SNAP_KEEP_H LOCAL_SNAP_MAX:FS_SNAP_MAX; do
		_bs_old=${_bs_k%%:*}; _bs_new=${_bs_k#*:}
		_bs_conf="$T_ROOT/old-$_bs_old.conf"
		printf '%s="x"\n' "$_bs_old" >"$_bs_conf"
		_bs_out=$(MY_TM_CONFIG="$_bs_conf" "$T_MYTM" --completion 2>&1; echo "rc=$?")
		t_match "$_bs_old is refused, not ignored" "$_bs_out" "$_bs_old is no longer read"
		t_match "(and $_bs_new is named as the one to use)" "$_bs_out" "$_bs_new"
		t_eq "(and the run stops)" \
			"$(printf '%s\n' "$_bs_out" | awk -F= '/^rc=/ { print ($2 == 0 ? "0" : "non-zero") }')" "non-zero"
		rm -f "$_bs_conf"
	done

	## ...and the case that would make the refusal confidently WRONG: a set
	## function is DOCUMENTED to assign BACKUP_SCHEDULE for one set, and that
	## assignment happens when the function is CALLED -- long after the
	## refusal, which only ever sees what the config set at the top level.
	## Refusing it would stop every machine that configures a second set.
	_bs_conf="$T_ROOT/set-fn.conf"
	cat >"$_bs_conf" <<-'_BSFN'
	BACKUP_SETS="nightly"
	set_backup_parameters() {
		case "$1" in
			nightly) BACKUP_SCHEDULE="03:00" ;;
		esac
	}
	_BSFN
	_bs_out=$(MY_TM_CONFIG="$_bs_conf" "$T_MYTM" --completion 2>&1; echo "rc=$?")
	t_eq "a set function assigning BACKUP_SCHEDULE is NOT refused" \
		"$(printf '%s\n' "$_bs_out" | count_match 'BACKUP_SCHEDULE is no longer read')" "0"
	## ...and that this file is really being read: the SAME config, with the
	## name set at the top level too, is refused. Without this the check above
	## would pass just as well on a config nobody loaded.
	printf 'BACKUP_SCHEDULE="x"\n' >>"$_bs_conf"
	t_eq "(and the same config IS refused once it sets the name at top level)" \
		"$(MY_TM_CONFIG="$_bs_conf" "$T_MYTM" --completion 2>&1 | count_match 'BACKUP_SCHEDULE is no longer read')" "1"
	rm -f "$_bs_conf"

	CONFIG_SOURCED="$_bs_save_c"; BACKUP_SETS="$_bs_save_s"
	return 0
}

## The ccc engine. Adversarial: the two ways it could quietly do nothing --
## a target my-tm cannot split, and a CCC_CLI that is not there -- have to be
## refusals, not a backup that "succeeded" having run no task. And the
## Time Machine path must not be entered for it: tmutil on a CCC set would
## back up the wrong thing entirely.
t_test_backup_ccc() {
	printf '\nThe ccc engine\n'
	_cc_save_cli="$CCC_CLI"; _cc_save_t="${BACKUP_TARGET:-}"
	_cc_save_e="${BACKUP_ENGINE:-}"
	# shellcheck disable=SC2031  # saved and restored in THIS shell; the subshell shellcheck sees is backup_param's
	_cc_save_b="$NOTIFY_BEGIN"
	# shellcheck disable=SC2031  # ditto
	_cc_save_n="$NOTIFY_END"
	NOTIFY_BEGIN=0; NOTIFY_END=0

	t_eq "a target splits into task and volume" \
		"$(ccc_target_split 'CCC Backup Task@bkp-ccc' | tr '\t' '|')" "CCC Backup Task|bkp-ccc"
	t_eq "and on the LAST @, so a task may contain one" \
		"$(ccc_target_split 'a@b@vol' | tr '\t' '|')" "a@b|vol"
	t_match "a target with no volume is refused" \
		"$( ( ccc_target_split 'just a task' ) 2>&1 )" "<task>@<volume>"

	CCC_CLI="$T_ROOT/nosuch-ccc"; BACKUP_TARGET='T@bkp-ccc'
	t_match "a CCC_CLI that is not executable is refused" \
		"$( ( backup_ccc start ) 2>&1 )" "not an executable"

	## a stub that records what it was called with
	CCC_CLI="$T_ROOT/ccc"
	# shellcheck disable=SC2016  # writing a stub script: $* and $T_CCC_RC are ITS own
	printf '#!/bin/dash\nprintf "ccc %%s\\n" "$*" >>"%s"\nexit ${T_CCC_RC:-0}\n' "$(t_calls)" >"$CCC_CLI"
	chmod 755 "$CCC_CLI"
	_cc_n() { count_lines < "$(t_calls)"; }

	_b=$(_cc_n); backup_ccc start >/dev/null 2>&1
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_match "start runs the task and waits for it" "$_new" 'ccc --start=T --watch'
	t_match "and mounts the volume first" "$_new" "diskutil mount bkp-ccc"

	_b=$(_cc_n); backup_ccc stop >/dev/null 2>&1
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_match "stop names the task" "$_new" 'ccc --stop=T'

	_b=$(_cc_n); ( T_CCC_RC=4; export T_CCC_RC; backup_ccc start ) >/dev/null 2>&1
	t_eq "a task that fails is a failure" \
		"$( ( T_CCC_RC=4; export T_CCC_RC; backup_ccc start ) >/dev/null 2>&1; echo $?)" "4"

	## the engine branch: a ccc set must not reach tmutil
	_b=$(_cc_n)
	BACKUP_ENGINE="ccc"
	( backup_ccc start ) >/dev/null 2>&1
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_eq "and nothing of Time Machine's runs for it" \
		"$(printf '%s\n' "$_new" | count_match 'tmutil')" "0"

	rm -f "$CCC_CLI"
	CCC_CLI="$_cc_save_cli"; BACKUP_TARGET="$_cc_save_t"
	BACKUP_ENGINE="$_cc_save_e"; NOTIFY_BEGIN="$_cc_save_b"; NOTIFY_END="$_cc_save_n"
	return 0
}

t_test_post_backup() {
	printf '\nPost-backup disk action\n'
	_pb_save_v="$BACKUP_VOLUME"; _pb_save_p="$POST_BACKUP_DEFAULT"
	_pb_save_l="$CONFIG_SOURCED"
	# shellcheck disable=SC2031  # saved and restored in THIS shell; the subshell shellcheck sees is backup_param's
	_pb_save_f="$NO_EJECT_FLAGFILE"
	NO_EJECT_FLAGFILE="$T_ROOT/no-eject"
	CONFIG_SOURCED=""
	BACKUP_VOLUME="TestVol"

	## Where the log ends now, so each case reads only the calls IT made --
	## a count of matching lines is NOT a line offset, and using one as the
	## other made the "does not eject" case re-read the eject case above it.
	_pb_n() { count_lines < "$(t_calls)"; }

	POST_BACKUP_DEFAULT="eject"; unset BACKUP_VOLUME_RESOLVED
	_b=$(_pb_n); do_post_backup >/dev/null 2>&1
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_match "POST_BACKUP=eject ejects" "$_new" "diskutil eject /Volumes/TestVol"

	POST_BACKUP_DEFAULT="unmount"; unset BACKUP_VOLUME_RESOLVED
	_b=$(_pb_n); do_post_backup >/dev/null 2>&1
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_match "POST_BACKUP=unmount unmounts" "$_new" "diskutil unmountDisk /Volumes/TestVol"
	t_eq "and does NOT eject" "$(printf '%s\n' "$_new" | count_match 'eject')" "0"

	POST_BACKUP_DEFAULT="none"; unset BACKUP_VOLUME_RESOLVED
	_b=$(_pb_n); do_post_backup >/dev/null 2>&1
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_eq "POST_BACKUP=none touches the disk with nothing" \
		"$(printf '%s\n' "$_new" | count_match 'diskutil')" "0"

	## The file LISTS what is not ejected, one SET or ENGINE name per line.
	## Adversarial: the EMPTY file of the old meaning ("exists = never eject")
	## would read as "suppress nothing" under the list rule, and a machine
	## that had ejecting turned off would start ejecting at 03:00. It has to
	## migrate instead.
	POST_BACKUP_DEFAULT="eject"; unset BACKUP_VOLUME_RESOLVED
	: >"$NO_EJECT_FLAGFILE"
	_b=$(_pb_n); do_post_backup >/dev/null 2>&1
	t_eq "an empty file is written as \`all\`, not read as nothing" \
		"$(cat "$NO_EJECT_FLAGFILE")" "all"
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_eq "(so it still suppresses the policy entirely)" \
		"$(printf '%s\n' "$_new" | count_match 'diskutil')" "0"

	printf 'nightly\n' >"$NO_EJECT_FLAGFILE"
	_b=$(_pb_n); do_post_backup >/dev/null 2>&1
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_match "a name that is not this backup's leaves the policy alone" "$_new" "diskutil eject"
	BACKUP_SET="nightly"
	_b=$(_pb_n); do_post_backup >/dev/null 2>&1
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_eq "its own name suppresses it" "$(printf '%s\n' "$_new" | count_match 'diskutil')" "0"
	BACKUP_SET="other"; BACKUP_ENGINE="nightly"
	_b=$(_pb_n); do_post_backup >/dev/null 2>&1
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_eq "and so does its engine's" "$(printf '%s\n' "$_new" | count_match 'diskutil')" "0"
	unset BACKUP_SET BACKUP_ENGINE

	## the list is edited by name, and bare means everything / nothing
	no_eject_set add nightly weekly >/dev/null 2>&1
	t_eq "two names are added" "$(no_eject_names | tr '\n' ' ')" "nightly weekly "
	no_eject_set rm nightly >/dev/null 2>&1
	t_eq "one is taken off" "$(no_eject_names | tr '\n' ' ')" "weekly "
	no_eject_set add >/dev/null 2>&1
	t_eq "bare --no-eject writes all" "$(no_eject_names | grep -cx all)" "1"
	no_eject_set rm >/dev/null 2>&1
	t_eq "bare --eject clears the list" "$(no_eject_names | count_lines)" "0"
	rm -f "$NO_EJECT_FLAGFILE"

	POST_BACKUP_DEFAULT="eject"
	# shellcheck disable=SC2016  # writing a config file: $LOCATION is its own
	printf 'set_location_parameters() {\n\tcase "$LOCATION" in\n\t\tstore) POST_BACKUP="unmount" ;;\n\t\tother) POST_BACKUP="none" ;;\n\tesac\n}\n' >"$T_ROOT/pb-params.conf"
	CONFIG_SOURCED=" $T_ROOT/pb-params.conf"
	t_eq "a per-location value beats POST_BACKUP_DEFAULT" \
		"$(post_backup_policy store)" "unmount"
	t_eq "and a location not named falls back to it" \
		"$(post_backup_policy nosuch)" "eject"
	## the backup itself must find the location behind its volume, or no
	## per-location value would ever reach the one command it exists for
	BACKUP_VOLUME="store"; unset BACKUP_VOLUME_RESOLVED
	_b=$(_pb_n); do_post_backup >/dev/null 2>&1
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_match "the backup volume's own POST_BACKUP applies after a backup" "$_new" "diskutil unmountDisk /Volumes/store"
	BACKUP_VOLUME="TestVol"; unset BACKUP_VOLUME_RESOLVED
	CONFIG_SOURCED=""; rm -f "$T_ROOT/pb-params.conf"

	_bad=$( ( POST_BACKUP_DEFAULT="sleep"; post_backup_policy store ) 2>&1 >/dev/null )
	t_match "an unknown value is refused, not silently defaulted" "$_bad" "none, unmount or eject"

	## REGRESSION: BACKUP_VOLUME="" used to mean "do nothing", while
	## tmutil startbackup wrote to its destination regardless -- my-tm backed
	## up to a disk it refused to name, mount or release.
	BACKUP_VOLUME=""; unset BACKUP_VOLUME_RESOLVED
	t_eq "an empty BACKUP_VOLUME resolves from tmutil" "$(backup_volume)" "store"
	POST_BACKUP_DEFAULT="eject"; unset BACKUP_VOLUME_RESOLVED
	_b=$(_pb_n); do_post_backup >/dev/null 2>&1
	_new=$(sed -n "$(( _b + 1 )),\$p" "$(t_calls)")
	t_match "and the action reaches that volume" "$_new" "diskutil eject /Volumes/store"

	## A disk my-tm just put to sleep must not be woken by a daemon two
	## minutes later -- that is what defeated the whole feature before.
	POST_BACKUP_DEFAULT="eject"; unset BACKUP_VOLUME_RESOLVED
	if loc_is_quiet store; then t_ok "a location with a post-backup action is quiet"
	else t_bad "store should be quiet under POST_BACKUP=eject" ""; fi
	POST_BACKUP_DEFAULT="none"; unset BACKUP_VOLUME_RESOLVED
	if loc_is_quiet store; then t_bad "POST_BACKUP=none must not make it quiet" ""
	else t_ok "POST_BACKUP=none leaves it an ordinary location"; fi

	## ...and the rule has to hold where it is USED, not only where it is
	## decided: loc_open is what every daemon reaches the disk through.
	_pb_sv="$TRANSIENT_VOLUMES"; TRANSIENT_VOLUMES="$T_ROOT/pb.volumes"
	rm -f "$TRANSIENT_VOLUMES"
	BACKUP_VOLUME="UnmountedStore"; POST_BACKUP_DEFAULT="eject"
	unset BACKUP_VOLUME_RESOLVED
	printf 'quietstore\t/Volumes/UnmountedStore\t\n' >>"$T_ROOT/cache/locations.tsv"

	BACKGROUND_JOB=1
	: >"$(t_calls)"
	loc_open quietstore >/dev/null 2>&1
	t_eq "a daemon does not mount a quiet location" \
		"$(count_match 'diskutil mount' < "$(t_calls)")" "0"

	BACKGROUND_JOB=0
	: >"$(t_calls)"
	loc_open quietstore >/dev/null 2>&1
	t_eq "but an interactive command still does -- somebody asked" \
		"$(count_match 'diskutil mount UnmountedStore' < "$(t_calls)")" "1"
	cleanup_volumes >/dev/null 2>&1

	grep -v '^quietstore	' "$T_ROOT/cache/locations.tsv" >"$T_ROOT/cache/l.pb" &&
		mv "$T_ROOT/cache/l.pb" "$T_ROOT/cache/locations.tsv"
	rm -f "$TRANSIENT_VOLUMES"; TRANSIENT_VOLUMES="$_pb_sv"

	BACKUP_VOLUME="$_pb_save_v"; POST_BACKUP_DEFAULT="$_pb_save_p"
	CONFIG_SOURCED="$_pb_save_l"; NO_EJECT_FLAGFILE="$_pb_save_f"
	unset BACKUP_VOLUME_RESOLVED
}

t_test_version_output() {
	printf '\n--version\n'
	## a config of its own: the machine's (in the site's search directory) is not the
	## test's -- an old key name in it made this fail on one machine only
	: >"$T_ROOT/version.conf"
	_err=$( MY_TM_CONFIG="$T_ROOT/version.conf" "$T_MYTM" --version 2>&1 >/dev/null )
	t_eq "it prints no errors" "$_err" ""
	## ...which means nothing unless MY_TM_CONFIG is really what was read, so
	## prove it with a config that ANNOUNCES itself: one is plain shell, sourced
	## at startup. Testing the mechanism rather than borrowing some warning an
	## old name happens to produce -- that probe was config_rename_old_keys',
	## and it went with it.
	printf 'printf "config-probe\\n" >&2\n' >"$T_ROOT/version-probe.conf"
	_err=$( MY_TM_CONFIG="$T_ROOT/version-probe.conf" "$T_MYTM" --version 2>&1 >/dev/null )
	t_match "...and the config it reads is the test's own, not the machine's" "$_err" "config-probe"
	_out=$( MY_TM_CONFIG="$T_ROOT/version.conf" "$T_MYTM" --version 2>/dev/null )
	t_match "the version number is there" "$_out" "[0-9]\.[0-9]"
	t_match "and the file it ran from" "$_out" "my-tm"
	t_eq "the path is clean" "$(printf '%s' "$_out" | count_match '/./')" "0"
	t_eq "abs_path normalises a dot component" \
		"$(cd /tmp && abs_path ./x/y)" "/tmp/x/y"

	mkdir -p "$T_ROOT/vbin" "$T_ROOT/vglobal/bin"
	cp "$T_MYTM" "$T_ROOT/vglobal/bin/my-tm"
	chmod +x "$T_ROOT/vglobal/bin/my-tm"
	touch -t 202611301319 "$T_ROOT/vglobal/bin/my-tm"
	ln -s ../vglobal/bin/my-tm "$T_ROOT/vbin/my-tm"
	touch -h -t 202609281953 "$T_ROOT/vbin/my-tm"
	_lout=$( MY_TM_CONFIG="$T_ROOT/version.conf" "$T_ROOT/vbin/my-tm" --version 2>/dev/null )
	t_eq "through a symlink: prints the resolved file, not the link" \
		"$(printf '%s\n' "$_lout" | sed -n '2p')" "  $T_ROOT/vglobal/bin/my-tm"
	t_eq "and its own date, not the symlink's" \
		"$(printf '%s\n' "$_lout" | sed -n '3p')" "  2026-11-30 13:19"
	## the source is my-tm.sh, its deployed copy my-tm: both must name the
	## command my-tm, or my-rollout release cannot match the source to the copy
	cp "$T_MYTM" "$T_ROOT/vglobal/bin/my-tm.sh"
	chmod +x "$T_ROOT/vglobal/bin/my-tm.sh"
	_sout=$( MY_TM_CONFIG="$T_ROOT/version.conf" "$T_ROOT/vglobal/bin/my-tm.sh" --version 2>/dev/null )
	t_eq "run as my-tm.sh: names the command my-tm" \
		"$(printf '%s\n' "$_sout" | sed -n '1s/ .*//p')" "my-tm"
	rm -rf "$T_ROOT/vbin" "$T_ROOT/vglobal"

	## REGRESSION (my-appleRAID on ada, 2026-12-09): 'my-rollout release' does not
	## tag, so after the untagged v8.3 release and one commit --version read
	## 'v8.3+27 (v8.2-27-g6f0cfe9: 27 commit(s) past v8.2, unreleased ...)' -- the
	## number from the release, the count from the last tag; a copy with no git
	## read its stale describe stamp the same way. Tag 0.9.1, release 0.9.2
	## untagged, commit once: one base, the release commit. The tool sits in a
	## folder of a shared repo, as in /LINKS/src: a sibling's commit is not its.
	_vr="$T_ROOT/vrepo"
	_vt="$_vr/sh/my-tm"
	mkdir -p "$_vt" "$_vr/sh/other" "$T_ROOT/vnogit" "$T_ROOT/vforeign"
	## the user's own git config (hooks, signing) is not the test's
	_vg() { _vg_d=$1; shift
		GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$_vg_d" \
			-c user.name=t -c user.email=t@example.invalid "$@" >/dev/null 2>&1; }
	_vv() { MY_TM_CONFIG="$T_ROOT/version.conf" "$1" --version 2>/dev/null | sed -n '1p'; }
	_vrel() {                   # <version> <stamp>: this suite's file as that release
		sed -e "s/^MY_TM_VERSION=.*/MY_TM_VERSION=\"$1\"/" \
		    -e "s/^SCRIPT_COMMIT=.*/SCRIPT_COMMIT=\"$2\"/" "$T_MYTM" >"$_vt/my-tm.sh"
		chmod 755 "$_vt/my-tm.sh"
	}
	_vg "$_vr" init -q
	_vrel 0.9.1 ""
	_vg "$_vr" add sh; _vg "$_vr" commit -q -m "release 0.9.1"; _vg "$_vr" tag v0.9.1
	echo work >"$_vt/README"; _vg "$_vr" add sh; _vg "$_vr" commit -q -m "work past 0.9.1"
	_vbase=$(git -C "$_vr" rev-parse --short HEAD)
	_vrel 0.9.2 "$_vbase"
	_vg "$_vr" commit -q -a -m "my-tm: release 0.9.2"
	_vrc=$(git -C "$_vr" rev-parse --short HEAD)
	_vout=$(_vv "$_vt/my-tm.sh")
	t_match "at the untagged release: the release commit is the base" \
		"$_vout" "^my-tm 0\.9\.2 ($_vrc: the 0\.9\.2 release commit, build "
	echo sibling >"$_vr/sh/other/README"; _vg "$_vr" add sh; _vg "$_vr" commit -q -m "a sibling's commit"
	echo test >>"$_vt/README"; _vg "$_vr" commit -q -a -m "one commit"
	_vhead=$(git -C "$_vr" rev-parse --short HEAD)
	_vout=$(_vv "$_vt/my-tm.sh")
	t_match "one commit past it, the sibling's not counted: '$_vout'" \
		"$_vout" "^my-tm 0\.9\.2+1 ($_vrc\.\.$_vhead: 1 commit(s) past the 0\.9\.2 release, unreleased, build "
	t_eq "...and the older tag 0.9.1 is no base" "$(printf '%s' "$_vout" | count_match '0.9.1')" "0"
	cp "$_vt/my-tm.sh" "$T_ROOT/vnogit/my-tm.sh"
	_vout=$(_vv "$T_ROOT/vnogit/my-tm.sh")
	t_match "a copy with no git shows its stamp only: '$_vout'" \
		"$_vout" "^my-tm 0\.9\.2 (commit $_vbase, build [0-9a-f]*)\$"
	## a copy promoted into a foreign repo (/LINKS/global) is not read by it
	_vg "$T_ROOT/vforeign" init -q
	cp "$_vt/my-tm.sh" "$T_ROOT/vforeign/my-tm.sh"
	_vg "$T_ROOT/vforeign" add my-tm.sh; _vg "$T_ROOT/vforeign" commit -q -m promote
	_vg "$T_ROOT/vforeign" tag v9.9
	_vout=$(_vv "$T_ROOT/vforeign/my-tm.sh")
	t_match "a copy in a foreign repo shows its stamp only: '$_vout'" \
		"$_vout" "^my-tm 0\.9\.2 (commit $_vbase, build [0-9a-f]*)\$"
	rm -rf "$_vr" "$T_ROOT/vnogit" "$T_ROOT/vforeign"
}

## The suite runs in BLOCKS, in parallel. A place lost between them would be
## tests that never run and nobody notices -- the suite would just be quicker.
## Adversarial: the union of the blocks is checked against 1..n for sizes that
## divide evenly and ones that do not, and for more blocks than tests; and the
## pick is checked to RUN exactly its own places, by the numbers it gives them.
t_test_parallel_blocks_cover_every_test() {
	printf '\nThe blocks cover every test exactly once\n'
	for _pb_case in "120 16" "120 7" "7 120" "1 1" "5 5"; do
		_pb_n=${_pb_case% *}; _pb_j=${_pb_case#* }
		[ "$_pb_j" -gt "$_pb_n" ] && _pb_j=$_pb_n
		_pb_all=""
		_pb_b=0
		while [ "$_pb_b" -lt "$_pb_j" ]; do
			_pb_all="$_pb_all$(_rt_slice "$_pb_b" "$_pb_j" "$_pb_n" | tr ',' '\n')
"
			_pb_b=$(( _pb_b + 1 ))
		done
		_pb_got=$(printf '%s' "$_pb_all" | awk 'NF' | sort -n | tr '\n' ' ')
		_pb_want=$(awk -v n="$_pb_n" 'BEGIN{for (i = 1; i <= n; i++) printf "%d ", i}')
		t_eq "$_pb_n tests in $_pb_j blocks: every place once, none twice, none lost" \
			"$_pb_got" "$_pb_want"
	done

	## ...and a block RUNS the places it was dealt, under those numbers
	## the state of the suite RUNNING this test is saved and put back around
	## the probe: a subshell would do that by itself, but then shellcheck reads
	## every later use of these in _rt as a lost change
	_pb_sv_k=$_rt_k; _pb_sv_cur=$_rt_cur; _pb_sv_bad=$_rt_bad; _pb_sv_f=$_rt_filter
	_pb_sv_pick=${_rt_pick:-}; _pb_sv_tap=${_rt_tap:-}; _pb_sv_tf=$_rt_titles_file
	_rt_k=0; _rt_cur=""; _rt_bad=$T_FAIL; _rt_filter=""; _rt_titles_file=""
	_rt_pick="2 4"; _rt_tap="$T_ROOT/pick.tap"
	{
		for _pb_t in alpha beta gamma delta epsilon; do
			if _rt "$_pb_t"; then printf 'ran %s as %s\n' "$_pb_t" "$_rt_k"; fi
		done
		_rt ""
	} >"$T_ROOT/pick.out" 2>/dev/null
	## back to THIS block's own pick and stream -- emptying them would send the
	## next test's TAP line to stdout instead, and the number would be printed
	## twice: once in the block's own output, once by nobody
	_rt_pick=$_pb_sv_pick; _rt_tap=$_pb_sv_tap
	_rt_k=$_pb_sv_k; _rt_cur=$_pb_sv_cur; _rt_bad=$_pb_sv_bad; _rt_filter=$_pb_sv_f
	_rt_titles_file=$_pb_sv_tf
	t_eq "a block runs its own places, numbered by place" \
		"$(tr '\n' ' ' <"$T_ROOT/pick.out")" "ran beta as 2 ran delta as 4 "
	t_eq "and its TAP lines carry those same numbers" \
		"$(tr '\n' ' ' <"$T_ROOT/pick.tap")" "ok 2 - beta ok 4 - delta "
	rm -f "$T_ROOT/pick.out" "$T_ROOT/pick.tap"
}

## the guard: a test function left out of the run list would never run, and
## the suite would still end green -- so the list is held to the file. And
## `--run-tests --list` is what my-rollout's commit gate chooses tests from: a
## line naming another function than the one the list calls would make the
## gate skip the tests a change needs, so --list is held to the source too.
t_test_run_list_is_complete() {
	printf '\nThe run list names every test\n'
	_rl_def=$(sed -nE 's/^(t_test_[a-z0-9_]+)\(\).*/\1/p' "$T_MYTM")
	## the run list as the source writes it: <title> TAB <the function it calls>
	_rl_src=$(awk '
		/^_rt_list\(\) \{$/ { inlist = 1; next }
		inlist && /^\}$/   { exit }
		!inlist || /^[[:space:]]*_rt '\'''\''[[:space:]]*$/ || /^[[:space:]]*$/ { next }
		match($0, /^[[:space:]]+_rt ('\''the suite: [a-z0-9_]+'\''|[a-z0-9_]+)[[:space:]]+&& t_test_[a-z0-9_]+$/) {
			t = $0; sub(/^[[:space:]]+_rt /, "", t); sub(/[[:space:]]+&&.*/, "", t); gsub(/'\''/, "", t)
			f = $0; sub(/.*&& /, "", f)
			printf "%s\t%s\n", t, f; next }
		{ printf "unparsed\t%s\n", $0 }' "$T_MYTM")
	_rl_list=$(_rt_list_all)
	_rl_bad=$( { printf '%s\n' "$_rl_def" | sed 's/^/D	/'
	             printf '%s\n' "$_rl_src" | sed 's/^/S	/'
	             printf '%s\n' "$_rl_list" | sed 's/^/L	/'; } |
		awk -F '\t' '
		$1 == "D" { d[$2] = 1; next }
		$1 == "S" { ns++; s[ns] = $2 "\t" $3; sf[$3]++; st[$2]++
		            n = $2; sub(/^the suite: /, "", n)
		            if ($2 == "unparsed" || "t_test_" n != $3) print "misnamed:" $2 "/" $3
		            next }
		$1 == "L" { nl++; l[nl] = $2 "\t" $3; next }
		END {
			for (f in d) if (sf[f] != 1) print f " (in the list " sf[f] + 0 "x)"
			for (f in sf) if (!(f in d)) print f " (no such test)"
			for (t in st) if (st[t] > 1) print "title " t " (" st[t] "x)"
			if (ns != nl) print "--list gives " nl + 0 " line(s), the list has " ns + 0
			else for (i = 1; i <= ns; i++) if (s[i] != l[i]) print "--list line " i ": " l[i]
		}' | LC_ALL=C sort | tr '\n\t' '  ' | sed 's/ $//')
	[ -n "$_rl_def" ] || _rl_bad="no t_test_ function found in $T_MYTM"
	t_eq "the run list names each of the $(printf '%s\n' "$_rl_def" | t_count_re .) test functions once, and --list says so" \
		"$_rl_bad" ""
}

## my-rollout's commit gate runs exactly the tests a change needs, by title.
## ADVERSARIAL: 'help' is a part of other titles too (completion_follows_help),
## so a --titles that selected the way FILTER does would run more than the one
## asked for -- and a title no test has must fail the run, never pass it by.
## The nested run must not inherit this block's MY_TM_RT_* (it would act as a
## block of this run and write into its TAP stream).
t_test_titles_run_exactly_those() {
	printf '\n--run-tests --titles runs exactly the tests it names\n'
	printf 'help\n\nhelp\n' >"$T_ROOT/titles.one"
	_tr_o=$(env -u MY_TM_RT_PICK -u MY_TM_RT_TAP MY_TM_TESTS_JOBS=1 \
		dash "$T_MYTM" --run-tests --titles "$T_ROOT/titles.one" 2>&1); _tr_rc=$?
	t_eq "one title, named twice: the plan is one test, and that one ran and passed" \
		"$(printf '%s\n' "$_tr_o" | grep -E '^(1\.\.|ok |not ok )' | tr '\n' ' ')[$_tr_rc]" "1..1 ok 1 - help [0]"
	printf 'help\nno_such_test\n' >"$T_ROOT/titles.unknown"
	_tr_o=$(env -u MY_TM_RT_PICK -u MY_TM_RT_TAP MY_TM_TESTS_JOBS=1 \
		dash "$T_MYTM" --run-tests --titles "$T_ROOT/titles.unknown" 2>&1); _tr_rc=$?
	t_eq "a title no test has fails the run, and the known one still runs" \
		"$(printf '%s\n' "$_tr_o" | grep -E '^(1\.\.|ok |not ok )' | tr '\n' ' ')[$_tr_rc]" "1..1 ok 1 - help [1]"
	t_match "the summary, the last line, names it" "$(printf '%s\n' "$_tr_o" | tail -n 1)" \
		"1 title(s) name no test of the run list: 'no_such_test'$"
	## an empty FILE selects nothing -- asked of the selection itself, in this
	## process: a nested run would be the WHOLE suite if it selected everything
	_tr_sv_f=$_rt_titles_file; _tr_sv_t=$_rt_titles
	_rt_titles_file="$T_ROOT/titles.none"; _rt_titles=""
	_tr_sel=$(_rt_want help && echo selected || echo none)
	_rt_titles_file=$_tr_sv_f; _rt_titles=$_tr_sv_t
	t_eq "an empty FILE selects no test" "$_tr_sel" "none"
	rm -f "$T_ROOT/titles.one" "$T_ROOT/titles.unknown"
}

## Live Time Machine backup status in `status`: an APFS backup reports the
## whole volume's Backup Projected Stats as totalBytes even the day after a
## completed backup, which looks like a full re-copy and produces huge early
## ETAs. `status` must name a running backup and explain APFS projected
## totalBytes when Percent already outruns bytes/totalBytes or when totalBytes
## matches the Data volume despite a prior backup (even one recorded only in
## usage.<loc>.tsv), while staying silent on an idle Mac and not claiming
## propagation on a genuine first backup or small incremental.
t_test_status_reports_running_tm_backup() {
	printf '\nstatus reports a running Time Machine backup and explains APFS projected totalBytes\n'
	_sr_stub="$(t_stub_dir)/tmutil"
	cp -p "$_sr_stub" "$T_ROOT/tmutil.sr"
	_sr_no_dest=0
	_sr_set_status() {
		cat >"$T_ROOT/tm.status.out"
		{
			printf '#!/bin/sh\n'
			# shellcheck disable=SC2016  # $1 expands when the stub runs
			printf 'if [ "$1" = "status" ]; then cat "%s/tm.status.out"; exit 0; fi\n' "$T_ROOT"
			if [ "$_sr_no_dest" = "1" ]; then
				# shellcheck disable=SC2016  # $1 expands when the stub runs
				printf 'if [ "$1" = "destinationinfo" ]; then exit 0; fi\n'
			fi
			printf 'exec "%s" "$@"\n' "$T_ROOT/tmutil.sr"
		} >"$_sr_stub"
		chmod 0755 "$_sr_stub"
	}
	_sr_save_data="$DATA_VOL_USED_BYTES"
	DATA_VOL_USED_BYTES="550829555712" # 513 GiB

	## 1. Idle (Running = 0): nothing printed about a live backup
	_sr_set_status <<'_EOF'
Backup session status:
{
    Running = 0;
}
_EOF
	_sr_out=$(cmd_status 2>&1)
	t_eq "idle Time Machine: no live backup line" \
		"$(printf '%s\n' "$_sr_out" | count_match 'Time Machine: ')" "0"

	## Isolate destinations and snapshot cache so prior backups come ONLY from
	## usage.remote.tsv (mirroring a network destination whose share root shows
	## no snapshots in status).
	_sr_locs_save=$(cat "$T_ROOT/cache/locations.tsv")
	_sr_cf=$(snapshots_cache_file)
	_sr_had_cf=0
	if [ -f "$_sr_cf" ]; then
		cp -p "$_sr_cf" "$T_ROOT/snapshots.cache.sr"
		_sr_had_cf=1
		rm -f "$_sr_cf"
	fi
	_sr_no_dest=1
	printf 'remote\t/Volumes/AbsentShare\t\n' >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop

	## 2. Early run the day after a completed backup: totalBytes = 513 GiB
	## (550.8 GB), bytes = 4.15 GiB, ETA ~17h, prior backup known only from
	## usage.<loc>.tsv (remote row itself shows no snapshots)
	printf '%s\t980000000000\t3100000000000\t51\t2026-12-23-091501\n' "$(( $(now_epoch) - 57600 ))" \
		>"$T_ROOT/cache/usage.remote.tsv"
	_sr_set_status <<'_EOF'
Backup session status:
{
    BackupPhase = Copying;
    DestinationMountPoint = "/Volumes/Backups of Test";
    Progress =     {
        Percent = "0.008098";
        TimeRemaining = "63952";
        bytes = 4460511232;
        files = 420;
        totalBytes = 550802976768;
        totalFiles = 3121257;
    };
    Running = 1;
}
_EOF
	_sr_out=$(cmd_status 2>&1)
	t_match "early run: status names phase, <1%, destination, copied, projected and ETA" "$_sr_out" \
		"Time Machine: Copying <1% to /Volumes/Backups of Test -- 4.15G copied (420 files) of 513.0G projected (3121257 items), ~17h left"
	t_match "early run with prior backup in usage.tsv: explains APFS projected totalBytes" "$_sr_out" \
		"matches the Data volume.*despite a prior backup -- APFS Time Machine reports the whole volume as totalBytes"

	## 3. Mid-run: Percent (71%) far ahead of bytes/totalBytes (2%) directly proves propagation
	_sr_set_status <<'_EOF'
Backup session status:
{
    BackupPhase = Copying;
    DestinationMountPoint = "/Volumes/Backups of Test";
    Progress =     {
        Percent = "0.7093077942971392";
        TimeRemaining = "3681.84";
        bytes = 11478876160;
        files = 12830;
        totalBytes = 550802976768;
        totalFiles = 3121257;
    };
    Running = 1;
}
_EOF
	_sr_out=$(cmd_status 2>&1)
	t_match "mid-run: status shows 71%, copied, projected and ~1h left" "$_sr_out" \
		"Time Machine: Copying 71% to /Volumes/Backups of Test -- 10.7G copied (12830 files) of 513.0G projected (3121257 items), ~1h left"
	t_match "mid-run: proves propagation directly from Percent vs copied" "$_sr_out" \
		"totalBytes (513.0G) is the APFS volume's projected size, not bytes to copy -- unchanged files are propagated (71% done with 10.7G copied)"

	## 4. Genuine first backup (no prior backup anywhere, low Percent matching bytes/totalBytes):
	## reports the backup, does NOT claim a prior backup or propagation
	rm -f "$T_ROOT/cache/usage.remote.tsv"
	_sr_set_status <<'_EOF'
Backup session status:
{
    BackupPhase = Copying;
    DestinationMountPoint = "/Volumes/Backups of Test";
    Progress =     {
        Percent = "0.008098";
        TimeRemaining = "63952";
        bytes = 4460511232;
        files = 420;
        totalBytes = 550802976768;
        totalFiles = 3121257;
    };
    Running = 1;
}
_EOF
	_sr_out=$(cmd_status 2>&1)
	t_match "first backup: still names the running backup" "$_sr_out" \
		"Time Machine: Copying <1% to /Volumes/Backups of Test"
	t_eq "first backup: does not invent a prior-backup or propagation claim" \
		"$(printf '%s\n' "$_sr_out" | count_match 'APFS')" "0"

	## 5. Small incremental backup (2 GB totalBytes on 513 GiB disk): no full-volume note
	printf '%s\t980000000000\t3100000000000\t51\t2026-12-23-091501\n' "$(( $(now_epoch) - 3600 ))" \
		>"$T_ROOT/cache/usage.remote.tsv"
	_sr_set_status <<'_EOF'
Backup session status:
{
    BackupPhase = Copying;
    DestinationMountPoint = "/Volumes/Backups of Test";
    Progress =     {
        Percent = "0.50";
        TimeRemaining = "120";
        bytes = 1073741824;
        files = 50;
        totalBytes = 2147483648;
        totalFiles = 100;
    };
    Running = 1;
}
_EOF
	_sr_out=$(cmd_status 2>&1)
	t_match "small incremental: names backup" "$_sr_out" \
		"Time Machine: Copying 50% to /Volumes/Backups of Test -- 1.00G copied (50 files) of 2.00G projected (100 items), ~2m left"
	t_eq "small incremental: no full-volume APFS explanation" \
		"$(printf '%s\n' "$_sr_out" | count_match 'APFS')" "0"

	## 6. Preparing phase (Percent = -1, no bytes/totalBytes): clean line, no bogus 0%
	_sr_set_status <<'_EOF'
Backup session status:
{
    BackupPhase = FindingChanges;
    DestinationMountPoint = "/Volumes/Backups of Test";
    Progress =     {
        Percent = "-1";
    };
    Running = 1;
}
_EOF
	_sr_out=$(cmd_status 2>&1)
	t_match "preparing phase: shows phase and destination without bogus percent or bytes" "$_sr_out" \
		"Time Machine: FindingChanges to /Volumes/Backups of Test$"

	DATA_VOL_USED_BYTES="$_sr_save_data"
	mv -f "$T_ROOT/tmutil.sr" "$_sr_stub"
	if [ "$_sr_had_cf" = "1" ]; then
		mv -f "$T_ROOT/snapshots.cache.sr" "$_sr_cf"
	else
		rm -f "$_sr_cf"
	fi
	printf '%s\n' "$_sr_locs_save" >"$T_ROOT/cache/locations.tsv"
	locations_run_cache_drop
	rm -f "$T_ROOT/cache/usage.remote.tsv" "$T_ROOT/tm.status.out"
}

## The run list: the tests in the order they run, one title and its function
## each -- t_test_<title>, or for a static test (source only, seconds) the
## title 'the suite: <name>' and t_test_<name>. It is walked to count the
## plan, then to run, so the plan always comes from this same list; --list
## walks it to print '<title> TAB <function>'. The FILTER picks the titles
## that contain it, --titles <FILE> the titles FILE lists. Some tests read
## state an earlier one left behind, so the order is part of the suite.
_rt_list() {
	_rt ids                                  && t_test_ids
	_rt handles                              && t_test_handles
	_rt ttl                                  && t_test_ttl
	_rt format                               && t_test_format
	_rt manifest                             && t_test_manifest
	_rt states                               && t_test_states
	_rt previous_is_not_a_state              && t_test_previous_is_not_a_state
	_rt thin                                 && t_test_thin
	_rt config                               && t_test_config
	_rt location_parameters                  && t_test_location_parameters
	_rt locations                            && t_test_locations
	_rt handle_characters                    && t_test_handle_characters
	_rt one_shared_location_list             && t_test_one_shared_location_list
	_rt ladder                               && t_test_ladder
	_rt mount_records                        && t_test_mount_records
	_rt version_store                        && t_test_version_store
	_rt atomic                               && t_test_atomic
	_rt plists                               && t_test_plists
	_rt rm_dryrun                            && t_test_rm_dryrun
	_rt help                                 && t_test_help
	_rt paths                                && t_test_paths
	_rt version_output                       && t_test_version_output
	_rt backup_sets                          && t_test_backup_sets
	_rt backup_ccc                           && t_test_backup_ccc
	_rt post_backup                          && t_test_post_backup
	_rt backup_already_running               && t_test_backup_already_running
	_rt backup_volume_unmounted              && t_test_backup_volume_unmounted
	_rt backup_result                        && t_test_backup_result
	_rt trigger_once_a_day                   && t_test_trigger_once_a_day
	_rt cache_excluded                       && t_test_cache_excluded
	_rt config_search_order                  && t_test_config_search_order
	_rt attach_progress                      && t_test_attach_progress
	_rt status_marks_guide_the_reader        && t_test_status_marks_guide_the_reader
	_rt status_reports_running_tm_backup     && t_test_status_reports_running_tm_backup
	_rt image_read_without_attaching         && t_test_image_read_without_attaching
	_rt completion_follows_help              && t_test_completion_follows_help
	_rt failed_read_is_not_absent            && t_test_failed_read_is_not_absent
	_rt user_on_a_root_cache                 && t_test_user_on_a_root_cache
	_rt space_is_one_series                  && t_test_space_is_one_series
	_rt remote_failure_is_not_unread         && t_test_remote_failure_is_not_unread
	_rt index_answers_are_kept               && t_test_index_answers_are_kept
	_rt index_is_shared_only                 && t_test_index_is_shared_only
	_rt superscript_marks_and_alignment      && t_test_superscript_marks_and_alignment
	_rt status_remembered_space              && t_test_status_remembered_space
	_rt suite_never_notifies_a_person        && t_test_suite_never_notifies_a_person
	_rt ssh_never_becomes_a_master           && t_test_ssh_never_becomes_a_master
	_rt status_asks_remotes_for_their_cache  && t_test_status_asks_remotes_for_their_cache
	_rt find_searches_only_the_stores_index  && t_test_find_searches_only_the_stores_index
	_rt bare_command_words                   && t_test_bare_command_words
	_rt every_dash_is_explained              && t_test_every_dash_is_explained
	_rt add_caches_what_it_opened            && t_test_add_caches_what_it_opened
	_rt status_footnotes                     && t_test_status_footnotes
	_rt attach_estimate                      && t_test_attach_estimate
	_rt attach_message_is_about_this_disk    && t_test_attach_message_is_about_this_disk
	_rt attach_is_not_orphaned               && t_test_attach_is_not_orphaned
	_rt json_cached_opens_nothing            && t_test_json_cached_opens_nothing
	_rt path_named_store_is_never_opened     && t_test_path_named_store_is_never_opened
	_rt attach_lock_waits_for_an_owner       && t_test_attach_lock_waits_for_an_owner
	_rt attach_one_at_a_time                 && t_test_attach_one_at_a_time
	_rt remote_progress_reaches_the_caller   && t_test_remote_progress_reaches_the_caller
	_rt remote_command_is_bounded            && t_test_remote_command_is_bounded
	_rt lsof_never_answers                   && t_test_lsof_never_answers
	_rt install_never_walks_mounts           && t_test_install_never_walks_mounts
	_rt install_builds_no_tree               && t_test_install_builds_no_tree
	_rt runs_without_home                    && t_test_runs_without_home
	_rt autodetect_mode                      && t_test_autodetect_mode
	_rt cache_unreadable                     && t_test_cache_unreadable
	_rt install_config                       && t_test_install_config
	_rt install_logs                         && t_test_install_logs
	_rt job_plist_streams                    && t_test_job_plist_streams
	_rt cpu_budget                           && t_test_cpu_budget
	_rt job_says_who_installed_it            && t_test_job_says_who_installed_it
	_rt network_volume_of                    && t_test_network_volume_of
	_rt opt_in_indexing                      && t_test_opt_in_indexing
	_rt index_timing                         && t_test_index_timing
	_rt index_waits_out_a_backup             && t_test_index_waits_out_a_backup
	_rt headless_health_notifies             && t_test_headless_health_notifies
	_rt ssh_locations                        && t_test_ssh_locations
	_rt health_scope                         && t_test_health_scope
	_rt every_default_is_offered             && t_test_every_default_is_offered
	_rt remote_add_and_install               && t_test_remote_add_and_install
	_rt unrecorded_mounts                    && t_test_unrecorded_mounts
	_rt private_var_is_var                   && t_test_private_var_is_var
	_rt remote_install_dir                   && t_test_remote_install_dir
	_rt attention_todo                       && t_test_attention_todo
	_rt install_writes_a_config              && t_test_install_writes_a_config
	_rt install_uses_existing_my_tm          && t_test_install_uses_existing_my_tm
	_rt ls_columns_align                     && t_test_ls_columns_align
	_rt index_progress_visible               && t_test_index_progress_visible
	_rt status_index_size                    && t_test_status_index_size
	_rt run_cache                            && t_test_run_cache
	_rt interrupted_run_leaves_nothing       && t_test_interrupted_run_leaves_nothing
	_rt open_keeps_what_it_hands_over        && t_test_open_keeps_what_it_hands_over
	_rt loc_resolve                          && t_test_loc_resolve
	_rt vol_device                           && t_test_vol_device
	_rt launcher                             && t_test_launcher
	_rt install_launcher                     && t_test_install_launcher
	_rt little_snitch                        && t_test_little_snitch
	_rt mount_failure_says_why               && t_test_mount_failure_says_why
	_rt job_guidance                         && t_test_job_guidance
	_rt detection_dedup                      && t_test_detection_dedup
	_rt ejected_destination                  && t_test_ejected_destination
	_rt network_destination                  && t_test_network_destination
	_rt auto_mount_destinations              && t_test_auto_mount_destinations
	_rt verify_reports                       && t_test_verify_reports
	_rt locate_toolchain                     && t_test_locate_toolchain
	_rt indexer_exemption_expires            && t_test_indexer_exemption_expires
	_rt lookup_collapse                      && t_test_lookup_collapse
	_rt progress_goes_to_stderr              && t_test_progress_goes_to_stderr
	_rt usage_trend                          && t_test_usage_trend
	_rt version_store_pruning                && t_test_version_store_pruning
	_rt prune_without_version_store          && t_test_prune_without_version_store
	_rt delta_removals_by_path               && t_test_delta_removals_by_path
	_rt versions_any_walk_order              && t_test_versions_any_walk_order
	_rt presence_by_size_not_inode           && t_test_presence_by_size_not_inode
	_rt full_disk_access                     && t_test_full_disk_access
	_rt bundle_ownership                     && t_test_bundle_ownership
	_rt network_bundles                      && t_test_network_bundles
	_rt add_picker                           && t_test_add_picker
	_rt image_orphan_adoption                && t_test_image_orphan_adoption
	_rt snapshot_set_is_validated            && t_test_snapshot_set_is_validated
	_rt no_exclusive_size_claims             && t_test_no_exclusive_size_claims
	_rt index_increment_only_new             && t_test_index_increment_only_new
	_rt a_cut_short_walk_stays_unindexed     && t_test_a_cut_short_walk_stays_unindexed
	_rt snapshot_mounts_are_nobrowse         && t_test_snapshot_mounts_are_nobrowse
	_rt increment_names_are_claimed          && t_test_increment_names_are_claimed
	_rt status_says_waiting_not_idle         && t_test_status_says_waiting_not_idle
	_rt location_failures_stop_the_walk      && t_test_location_failures_stop_the_walk
	_rt index_walk_reports_its_result        && t_test_index_walk_reports_its_result
	_rt site_conf_gives_the_bases_the_search_and_the_offer && t_test_site_conf_gives_the_bases_the_search_and_the_offer
	_rt site_conf_unsearchable_is_an_error   && t_test_site_conf_unsearchable_is_an_error
	_rt detached_store_still_answers         && t_test_detached_store_still_answers
	_rt rm_needs_the_store                   && t_test_rm_needs_the_store
	_rt volume_paths                         && t_test_volume_paths
	_rt mount_root_fallback                  && t_test_mount_root_fallback
	_rt version_store_generation             && t_test_version_store_generation
	_rt local_list_never_cached              && t_test_local_list_never_cached
	_rt maintenance_keeps_other_tables       && t_test_maintenance_keeps_other_tables
	_rt commands_keep_other_tables           && t_test_commands_keep_other_tables
	_rt fs_snapshots                         && t_test_fs_snapshots
	_rt parallel_blocks_cover_every_test     && t_test_parallel_blocks_cover_every_test
	_rt titles_run_exactly_those             && t_test_titles_run_exactly_those
	_rt 'the suite: run_list_is_complete'    && t_test_run_list_is_complete
	_rt ''
}

## Open test $1 (and close the one before it with its 'ok K - name' line).
## Returns 0 only when $1 is to run now; in the counting pass it only counts,
## and in the listing pass (--list) it prints '<title> TAB <its function>'.
_rt() {
	if [ "$_rt_listing" = 1 ]; then
		[ -n "$1" ] && _rt_want "$1" && printf '%s\t%s\n' "$1" "$(_rt_function "$1")"
		return 1
	fi
	if [ "$_rt_counting" = 1 ]; then
		[ -n "$1" ] && _rt_want "$1" && _rt_n=$(( _rt_n + 1 ))
		return 1
	fi
	if [ -n "$_rt_cur" ]; then
		if [ "$T_FAIL" = "$_rt_bad" ]; then _rt_line="ok $_rt_k - $_rt_cur"
		else _rt_line="not ok $_rt_k - $_rt_cur"; fi
		## in a block, the TAP line goes to the shared stream the parent prints
		## from -- one printf of one short line, so two blocks cannot interleave
		if [ -n "${_rt_tap:-}" ]; then printf '%s\n' "$_rt_line" >>"$_rt_tap"
		else printf '%s\n' "$_rt_line"; fi
	fi
	_rt_cur=""
	{ [ -n "$1" ] && _rt_want "$1"; } || return 1
	## the number is the test's PLACE in the filtered list, not a count of the
	## ones this process ran: the blocks run in parallel, and a test must carry
	## the same number whatever block it lands in and whenever it finishes
	_rt_k=$(( _rt_k + 1 ))
	if [ -n "${_rt_pick:-}" ]; then     # no pick: this process runs them all
		case " $_rt_pick " in
			*" $_rt_k "*) : ;;
			*) return 1 ;;              # another block's test
		esac
	fi
	_rt_cur=$1; _rt_bad=$T_FAIL
	return 0
}
## Whether test title $1 is selected: by --titles, the titles its FILE lists,
## as whole lines; else the titles that contain the FILTER.
_rt_want() {
	if [ -n "$_rt_titles_file" ]; then
		case "$_RT_NL$_rt_titles$_RT_NL" in *"$_RT_NL$1$_RT_NL"*) return 0 ;; esac
		return 1
	fi
	case "$1" in *"$_rt_filter"*) return 0 ;; esac; return 1
}
_RT_NL='
'

## The function test title $1 runs: t_test_<title>, a static test's title
## carrying 'the suite: ' in front (my-rollout's commit gate runs those in every
## gated run). The run-list guard holds every line of _rt_list to this rule.
_rt_function() { printf 't_test_%s' "${1#the suite: }"; }

## The whole run list as --list prints it, whatever FILTER or --titles this
## run was given -- and that selection back as it was. Saved and put back,
## not left to a subshell: then shellcheck reads every later use of these in
## _rt as a lost change.
_rt_list_all() {
	_ra_l=$_rt_listing; _ra_f=$_rt_filter; _ra_t=$_rt_titles_file
	_rt_listing=1; _rt_filter=""; _rt_titles_file=""
	_rt_list
	_rt_listing=$_ra_l; _rt_filter=$_ra_f; _rt_titles_file=$_ra_t
}

## The places block <b> of <jobs> runs, of <n> tests: every place in exactly
## one block, dealt out by stride so the slow tests do not pile up in one of
## them. A place lost here would mean tests that silently never run.
_rt_slice() {                   # <block> <jobs> <n>  -> "1,17,33,..."
	awk -v b="$1" -v j="$2" -v n="$3" 'BEGIN{
		s = ""; for (i = b + 1; i <= n; i += j) s = s (s == "" ? "" : ",") i; print s }'
}

## A wrong --run-tests call: the one error, its option named in front.
_rt_usage_err() { err "--run-tests: $1"; }

run_tests() {
	T_WITH_SNAPSHOTS=0
	_rt_filter=""; _rt_listing=0; _rt_titles_file=""; _rt_titles=""
	while [ $# -gt 0 ]; do
		case "$1" in
			--with-snapshots) T_WITH_SNAPSHOTS=1 ;;
			--list) _rt_listing=1 ;;
			--titles)
				[ $# -ge 2 ] || _rt_usage_err "--titles needs a <FILE> of test titles, one per line"
				_rt_titles_file=$2; shift ;;
			-*) _rt_usage_err "unknown option '$1'  (see --help)" ;;
			*)  [ -z "$_rt_filter" ] || _rt_usage_err "one <FILTER> only, got '$_rt_filter' and '$1'"
			    _rt_filter=$1 ;;
		esac
		shift
	done
	[ -n "$_rt_filter" ] && [ -n "$_rt_titles_file" ] &&
		_rt_usage_err "a <FILTER> or --titles <FILE>, not both"
	if [ -n "$_rt_titles_file" ]; then
		[ -f "$_rt_titles_file" ] && [ -r "$_rt_titles_file" ] ||
			_rt_usage_err "--titles: '$_rt_titles_file' cannot be read -- name a file of test titles, one per line"
		## absolute, for the blocks; blank lines name nothing
		_rt_titles_file=$(abs_path "$_rt_titles_file")
		_rt_titles=$(grep -v '^[[:space:]]*$' "$_rt_titles_file" || true)
	fi
	## the run list, nothing run: my-rollout's commit gate reads it to choose the
	## tests a change needs, and hands their titles back by --titles
	if [ "$_rt_listing" = 1 ]; then
		_rt_list
		return 0
	fi
	if is_root; then
		printf ' !!! do not run the tests as root -- they must pass unprivileged.\n' >&2
		exit 1
	fi
	_rt_n=0; _rt_k=0; _rt_cur=""; _rt_bad=0
	_rt_counting=1; _rt_list; _rt_counting=0

	## A BLOCK of the suite (MY_TM_RT_PICK set by the parent below): it runs the
	## tests whose places it was given, in its own temp root, and writes its TAP
	## lines to the shared stream. Everything else it prints is its own output,
	## read by the parent when the block ends.
	if [ -n "${MY_TM_RT_PICK:-}" ]; then
		_rt_pick=$(printf '%s' "$MY_TM_RT_PICK" | tr ',' ' ')
		_rt_tap="${MY_TM_RT_TAP:-}"
		_rt_k=0
		printf '%s %s -- self test\n' "$US" "$MY_TM_VERSION"
		t_setup
		_rt_list
		t_teardown
		printf '\n%s passed, %s failed, %s skipped\n' "$T_PASS" "$T_FAIL" "$T_SKIP"
		[ "$T_FAIL" -eq 0 ] || return 1
		return 0
	fi

	## a title --titles names that no test has: said on the summary line (the
	## last, the one a watcher reads) and the run fails -- a gate must never
	## pass on a test that did not run
	_rt_unknown=""; _rt_unk_note=""
	if [ -n "$_rt_titles" ]; then
		_rt_all=$(_rt_list_all | cut -f 1)
		_rt_unknown=$(printf '%s\n' "$_rt_titles" | while IFS= read -r _rt_t; do
			case "$_RT_NL$_rt_all$_RT_NL" in
				*"$_RT_NL$_rt_t$_RT_NL"*) : ;;
				*) printf '%s\n' "$_rt_t" ;;
			esac
		done)
		[ -n "$_rt_unknown" ] && _rt_unk_note=" -- and $(printf '%s\n' "$_rt_unknown" | count_lines) title(s) name no test of the run list: $(printf '%s\n' "$_rt_unknown" | sed "s/.*/'&'/" | tr '\n' ' ' | sed 's/ $//')"
	fi

	printf '1..%s\n' "$_rt_n"
	printf '%s %s -- self test\n' "$US" "$MY_TM_VERSION"

	## The tests are INDEPENDENT -- every one of them passes alone -- so the
	## suite runs in BLOCKS, each its own process with its own temp root, all at
	## once: 120 tests took 3m08s one after another and a third of that was
	## waiting (a stub that sleeps, a bounded timeout). The places are dealt out
	## by stride, so the slow ones do not pile up in one block.
	_rt_jobs=${MY_TM_TESTS_JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 4)}
	case $_rt_jobs in ''|*[!0-9]*) _rt_jobs=4 ;; esac
	[ "$_rt_jobs" -gt "$_rt_n" ] && _rt_jobs=$_rt_n
	[ "$_rt_jobs" -lt 1 ] && _rt_jobs=1
	if [ "$_rt_jobs" -eq 1 ]; then
		t_setup
		_rt_k=0
		_rt_list
		t_teardown
		printf '\n%s passed, %s failed, %s skipped%s\n' "$T_PASS" "$T_FAIL" "$T_SKIP" "$_rt_unk_note"
		[ "$T_FAIL" -eq 0 ] && [ -z "$_rt_unknown" ] || return 1
		return 0
	fi
	_rt_self=$(abs_path "$0")
	## "0" is NOT empty, so ${T_WITH_SNAPSHOTS:+...} would hand every block the
	## flag and run the tests that take a REAL local snapshot
	_rt_ws=""; [ "$T_WITH_SNAPSHOTS" = "1" ] && _rt_ws="--with-snapshots"
	_rt_d=$(tmp_dir rt) || err "cannot create the test run dir"
	_rt_tapf="$_rt_d/tap"; : >"$_rt_tapf"
	_rt_b=0
	while [ "$_rt_b" -lt "$_rt_jobs" ]; do
		_rt_sel=$(_rt_slice "$_rt_b" "$_rt_jobs" "$_rt_n")
		if [ -n "$_rt_sel" ]; then
			( MY_TM_RT_PICK="$_rt_sel" MY_TM_RT_TAP="$_rt_tapf" \
			  "$_rt_self" --run-tests ${_rt_ws:+"$_rt_ws"} \
			  ${_rt_filter:+"$_rt_filter"} \
			  ${_rt_titles_file:+--titles} ${_rt_titles_file:+"$_rt_titles_file"} >"$_rt_d/b$_rt_b.out" 2>&1
			  printf '%s\n' "$?" >"$_rt_d/b$_rt_b.rc" ) &
		else
			printf '0\n' >"$_rt_d/b$_rt_b.rc"; : >"$_rt_d/b$_rt_b.out"
		fi
		_rt_b=$(( _rt_b + 1 ))
	done

	## the TAP lines as they arrive -- that is what a watcher (my-rollout go)
	## draws its row from, so they are printed while the blocks still run
	_rt_seen=0
	while :; do
		_rt_have=$(awk 'END{print NR+0}' "$_rt_tapf" 2>/dev/null || echo 0)
		if [ "$_rt_have" -gt "$_rt_seen" ]; then
			sed -n "$(( _rt_seen + 1 )),${_rt_have}p" "$_rt_tapf"
			_rt_seen=$_rt_have
		fi
		_rt_left=0
		_rt_b=0
		while [ "$_rt_b" -lt "$_rt_jobs" ]; do
			[ -f "$_rt_d/b$_rt_b.rc" ] || _rt_left=$(( _rt_left + 1 ))
			_rt_b=$(( _rt_b + 1 ))
		done
		[ "$_rt_left" -eq 0 ] && break
		sleep 0.2
	done
	wait
	_rt_have=$(awk 'END{print NR+0}' "$_rt_tapf" 2>/dev/null || echo 0)
	[ "$_rt_have" -gt "$_rt_seen" ] && sed -n "$(( _rt_seen + 1 )),${_rt_have}p" "$_rt_tapf"

	## then each block's own output, in one piece: interleaved blocks are
	## unreadable, and a reader wants the checks of one test together
	_rt_p=0; _rt_f=0; _rt_s=0; _rt_rc=0; _rt_nf=""
	_rt_b=0
	while [ "$_rt_b" -lt "$_rt_jobs" ]; do
		printf '\n >>> block %s of %s\n' "$(( _rt_b + 1 ))" "$_rt_jobs"
		grep -v -e '^1\.\.' -e "^$US $MY_TM_VERSION -- self test\$" "$_rt_d/b$_rt_b.out" 2>/dev/null |
			grep -v -e '^[0-9][0-9]* passed, ' || true
		_rt_sum=$(grep -e '^[0-9][0-9]* passed, ' "$_rt_d/b$_rt_b.out" 2>/dev/null | tail -n 1)
		_rt_p=$(( _rt_p + $(printf '%s' "$_rt_sum" | awk '{print $1+0}') ))
		_rt_f=$(( _rt_f + $(printf '%s' "$_rt_sum" | awk '{print $3+0}') ))
		_rt_s=$(( _rt_s + $(printf '%s' "$_rt_sum" | awk '{print $5+0}') ))
		[ "$(cat "$_rt_d/b$_rt_b.rc" 2>/dev/null || echo 1)" = "0" ] || _rt_rc=1
		## a word the shell could not run AT ALL. `F2` -- a function key that a
		## terminal wrote as two characters -- sat in a test from 2026-10-28,
		## printing "F2: not found" on every suite run on every machine, while
		## each run still ended in success: the line WAS printed, in the block
		## output above, and nobody read it. shellcheck cannot see it, because a
		## bare command name is valid shell (0 findings on the file that had it),
		## so the run itself has to refuse. Matched on dash's own shape --
		## "<file>: <line>: <word>: not found" -- which my-tm's own "config not
		## found: ..." and "$LITTLE_SNITCH not found -- ..." do not have.
		## the WHOLE line, not just the match: the file and the line number in
		## front of it are what the reader needs to find the word
		_rt_bad=$(grep -hE ': [0-9][0-9]*: [^ ]*: not found' "$_rt_d/b$_rt_b.out" 2>/dev/null | sort -u)
		[ -n "$_rt_bad" ] && _rt_nf="$_rt_nf$_rt_bad
"
		_rt_b=$(( _rt_b + 1 ))
	done
	rm -rf "$_rt_d"
	_rt_nfs=""
	if [ -n "$_rt_nf" ]; then
		warn "the run called a word the shell could not find -- a stray keystroke in the source, not a failing check:"
		printf '%s' "$_rt_nf" | while IFS= read -r _rt_l; do
			[ -n "$_rt_l" ] && minor "$_rt_l"
		done
		## the summary is the LAST line and the one a watcher reads, so it carries
		## the reason too: "0 failed" beside a non-zero exit is a contradiction,
		## and this run is exactly the case where no check failed
		_rt_nfs=" -- and $(printf '%s' "$_rt_nf" | count_lines) word(s) the shell could not find"
		_rt_rc=1
	fi
	[ -n "$_rt_unknown" ] && _rt_rc=1
	printf '\n%s passed, %s failed, %s skipped  (in %s blocks)%s%s\n' \
		"$_rt_p" "$_rt_f" "$_rt_s" "$_rt_jobs" "$_rt_nfs" "$_rt_unk_note"
	[ "$_rt_f" -eq 0 ] && [ "$_rt_rc" -eq 0 ] || return 1
	return 0
}

#############################################################################
main "$@"

