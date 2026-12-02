#!/bin/bash
# shellcheck disable=SC2088  # ("~/..." in messages is meant literally)
# run_claude: run Claude Code on one of several Claude accounts, each
# named after the card that pays for it.  `run_claude --help` for use;
# `run_claude --test` tests this script.  See README.md.
#
# The cards are listed in ~/.config/run_claude/accounts, one per line:
#     CARD  EMAIL  LAST4  ENDS
# (ENDS is the date the plan ends, or `-`).  `run_claude add` and
# `run_claude remove` keep it up to date; it can also be edited by hand.
#
# Each card has its own settings folder, ~/.claude-CARD/, holding its own
# sign in (`.credentials.json`, `.claude.json`); Claude Code is pointed at
# it with CLAUDE_CONFIG_DIR.  ~/.claude/ is not any card's: it is only the
# shared store, linked from every card's folder (past sessions and memory
# in projects/, settings.json, skills/, and the up-arrow history in
# history.jsonl).  Plain `claude` (which uses ~/.claude/) is signed out.
#
# `mirror` and `target` also read ~/.config/run_claude/config, with lines
#     admin PATH     the notes folder Claude works in (Next_Step.md);
#                    under $HOME, e.g. notes/admin
#     mirror PATH    another folder under $HOME that `mirror` keeps the
#                    same (any number of these lines)

set -u

self=$(readlink -f "${BASH_SOURCE[0]}")

# Used as the BROWSER while signing in: open the address in a Firefox
# private window, so the sign in can't land in a window that is already
# signed in to another account.
if [ -n "${RUN_CLAUDE_PRIVATE_BROWSER-}" ]; then
    exec firefox --private-window "$@"
fi

config_dir=${XDG_CONFIG_HOME:-$HOME/.config}/run_claude
accounts=$config_dir/accounts
settings=$config_dir/config
shared=$HOME/.claude
shared_names=(projects settings.json skills history.jsonl)
reserved=" list add remove mirror help test "
claude_bin=$HOME/.local/bin/claude
[ -x "$claude_bin" ] || claude_bin=claude
today=${RUN_CLAUDE_TODAY:-$(date +%F)}   # (RUN_CLAUDE_TODAY: for --test)

usage="usage: run_claude CARD [login | status | logout |
                        target NAME [--test] | claude options...]
       run_claude list | add CARD EMAIL LAST4 [ENDS] | remove CARD
       run_claude mirror HOST [status | push | pull]
       run_claude --test | --help"

die() { echo "run_claude: $*" >&2; exit 1; }

show_help() {
    cat <<EOF
$usage

Run Claude Code on the Claude account paid by CARD (e.g. blue, green).

Using a card:
  run_claude CARD                start Claude Code
  run_claude CARD --continue     carry on the last conversation in this
                                 folder (any other options go to \`claude\`)
  run_claude CARD --resume [ID]  pick a past conversation in this folder
                                 to carry on (or go straight to session ID)
  run_claude CARD -p "PROMPT"   one prompt, print the answer, exit
  run_claude CARD -p /usage      how much of CARD's allowance is used
  run_claude CARD login          sign in: claude.ai opens in a Firefox
                                 private window, CARD's email is filled in
                                 and put in the copy/paste buffer
  run_claude CARD status         which account it is signed in to, and
                                 when the sign in ends
  run_claude CARD logout         sign out
  run_claude CARD target NAME [--test]
                                 take charge of laptop NAME (TARGET) from
                                 here (CONTROLLER): \`ssh target\` reaches
                                 its own system, or else the Kubuntu USB
                                 drive booted on it (prints one line to
                                 type there); syncs the AI context, then
                                 starts Claude at Next_Step.md in the
                                 admin folder (see README.md), with
                                 UPGRADE_TARGET and UPGRADE_CONTROLLER
                                 set to the two machines' names
  The card name can be in any case (Blue, GREEN).

Managing cards (listed in $accounts):
  run_claude list                every card: email, card number, plan,
                                 when it renews (or ends, if canceled),
                                 and who it is signed in as
  run_claude add CARD EMAIL LAST4 [ENDS]
                                 add a card: LAST4 is the card's last 4
                                 digits; ENDS (YYYY-MM-DD) if its plan is
                                 canceled.  Then: run_claude CARD login
  run_claude remove CARD         sign it out and delete its own files
                                 (asks first; shared files are kept)

Keeping the AI context the same on two machines:
  run_claude mirror HOST         sync the admin folder, the mirror
                                 folders (both set in $settings) and
                                 Claude's memory for it with HOST, in
                                 whichever direction changed since the
                                 last sync (stops if both did)
  run_claude mirror HOST status  what a sync would do
  run_claude mirror HOST push|pull
                                 settle a clash: this copy wins (push) or
                                 HOST's does (pull)

  run_claude --test              test this script (touches nothing real)
  run_claude                     this help (also -h, --help)

Each card's settings are in ~/.claude-CARD/.  All cards share past
sessions and memory, settings.json, skills/ and the up-arrow history,
kept in ~/.claude/.  Before starting, it says which account the folder
is signed in to, and warns if that is not CARD's account.

Resuming a suspended session:
  Ctrl+Z puts a running Claude Code in the background; \`fg\` (in the
  same terminal) brings it back just as it was.  A session that has
  ended (closed, crashed, or out of allowance) can be carried on with
  --continue (the last one) or --resume (choose one), run from the same
  folder it was started in.  Because all cards share past sessions, it
  can be carried on with a different card, e.g. when one card's
  allowance runs out:  run_claude GREEN --continue

Details: $(dirname "$self")/README.md
EOF
}

# The card names in the accounts file.
cards() {
    [ -f "$accounts" ] && awk '$1 !~ /^#/ && NF { print $1 }' "$accounts"
}

# Set email, last4 and ends for card $1; fail if it isn't listed.
lookup() {
    local line
    [ -f "$accounts" ] || return 1
    line=$(awk -v c="$1" \
        '$1 !~ /^#/ && tolower($1) == c { print $2, $3, $4; exit }' \
        "$accounts")
    [ -n "$line" ] || return 1
    read -r email last4 ends <<<"$line"
    [ "${ends-}" = - ] && ends=
    return 0
}

card_dir() { echo "$HOME/.claude-$1"; }

# The email a settings folder is signed in to (empty if none).
signed_in_email() {
    python3 -I -c '
import json, sys
try:
    with open(sys.argv[1]) as f:
        print(json.load(f).get("oauthAccount", {}).get("emailAddress", ""))
except (OSError, ValueError):
    pass
' "$1/.claude.json"
}

# "PLAN RENEWS" for a settings folder ("-" for either if not known).  PLAN
# is the plan Claude Code reports now (pro, max, free, ...).  RENEWS is
# the next monthly anniversary, on or after today, of the local date the
# subscription started (the day claude.ai's billing page charges on); a
# day past the end of a month is that month's last day.
plan_info() {
    local status
    status=$(CLAUDE_CONFIG_DIR=$1 "$claude_bin" auth status --json 2>/dev/null)
    python3 -I -c '
import calendar, datetime as dt, json, sys
plan = renews = "-"
try:
    status = json.loads(sys.stdin.read() or "{}")
    if status.get("loggedIn"):
        plan = status.get("subscriptionType") or status.get("planTier") or "-"
except ValueError:
    pass
try:
    with open(sys.argv[1]) as f:
        start = json.load(f).get("oauthAccount", {}).get("subscriptionCreatedAt")
    if start and plan not in ("-", "free"):
        start = dt.datetime.fromisoformat(start.replace("Z", "+00:00"))
        start = start.astimezone().date()
        today = dt.date.fromisoformat(sys.argv[2])
        y, m = today.year, today.month
        while True:
            day = dt.date(y, m, min(start.day, calendar.monthrange(y, m)[1]))
            if day >= today and day > start:
                break
            y, m = (y + 1, 1) if m == 12 else (y, m + 1)
        renews = day.isoformat()
except (OSError, ValueError, TypeError, AttributeError):
    pass
print(plan, renews)
' "$1/.claude.json" "$today" <<<"$status"
}

# Make a card's folder, linking the shared things into it.
setup_dir() {
    local dir=$1 name
    mkdir -p "$dir" "$shared/projects" "$shared/skills" ||
        die "could not make $dir."
    [ -e "$shared/settings.json" ] || echo '{}' >"$shared/settings.json"
    [ -e "$shared/history.jsonl" ] || : >"$shared/history.jsonl"
    for name in "${shared_names[@]}"; do
        if [ -L "$dir/$name" ]; then
            continue
        elif [ -e "$dir/$name" ]; then
            echo "run_claude: warning: $dir/$name is not shared with" \
                "$shared/ (it is its own copy)." >&2
        else
            ln -s "$shared/$name" "$dir/$name" ||
                die "could not link $dir/$name."
        fi
    done
}

# Put text in the copy/paste buffer (Ctrl+V), on Wayland or X11.
to_clipboard() {
    if [ -n "${WAYLAND_DISPLAY-}" ] && command -v wl-copy >/dev/null; then
        printf %s "$1" | wl-copy
    elif command -v xclip >/dev/null; then
        printf %s "$1" | xclip -selection clipboard >/dev/null 2>&1
    else
        return 1
    fi
}

# Say which account card $card's folder is signed in to, and warn if it is
# the wrong one.  Returns 0 only when it is the card's account.
check_account() {
    local who
    who=$(signed_in_email "$dir")
    if [ -z "$who" ]; then
        echo "run_claude: not signed in yet.  Run: run_claude $card login" >&2
        return 1
    elif [ "${who,,}" != "${email,,}" ]; then
        echo "run_claude: WARNING: this folder is signed in to $who," \
            "not $email.  Run: run_claude $card logout, then" \
            "run_claude $card login" >&2
        return 1
    fi
    local plan renews
    read -r plan renews <<<"$(plan_info "$dir")"
    if [ -n "$ends" ]; then
        echo "run_claude: signed in to $who ($plan plan, ends on $ends)."
    elif [ "$renews" != - ]; then
        echo "run_claude: signed in to $who ($plan plan, renews on $renews)."
    else
        echo "run_claude: signed in to $who ($plan plan)."
    fi
    case $plan in
        pro | max | team | enterprise) ;;
        *)
            echo "run_claude: WARNING: the $card plan is now '$plan', which" \
                "may not include Claude Code.  run_claude list shows the" \
                "others." >&2
            ;;
    esac
}

cmd_list() {
    local c dir who state plan renews re date
    if [ -z "$(cards)" ]; then
        echo "run_claude: no cards yet.  Add one: run_claude add CARD EMAIL LAST4"
        return 0
    fi
    printf '%-10s %-30s %-8s %-5s %-6s %-10s  %s\n' CARD EMAIL NUMBER PLAN \
        R/E DATE "SIGNED IN"
    for c in $(cards); do
        lookup "${c,,}"
        dir=$(card_dir "${c,,}")
        who=$(signed_in_email "$dir")
        plan=- renews=-
        [ -n "$who" ] && read -r plan renews <<<"$(plan_info "$dir")"
        if [ -z "$who" ]; then
            state="no"
        elif [ "${who,,}" = "${email,,}" ]; then
            state="yes"
        else
            state="WRONG: $who"
        fi
        # One date: the end date if the plan is canceled, else the next
        # renewal.
        if [ -n "$ends" ]; then
            re=ends date=$ends
        elif [ "$renews" != - ]; then
            re=renews date=$renews
        else
            re=- date=-
        fi
        printf '%-10s %-30s %-8s %-5s %-6s %-10s  %s\n' "$c" "$email" \
            "...$last4" "$plan" "$re" "$date" "$state"
    done
}

cmd_add() {
    if [ $# -lt 3 ] || [ $# -gt 4 ]; then
        die "usage: run_claude add CARD EMAIL LAST4 [ENDS]"
    fi
    local c=${1,,} e=$2 l=$3 d=${4:--}
    [[ $c =~ ^[a-z][a-z0-9_-]*$ ]] ||
        die "card name '$1': use letters, digits, - or _, starting with a letter."
    [[ $reserved == *" $c "* ]] ||
        [[ $c == -* ]] && die "'$c' is a command word; pick another card name."
    lookup "$c" && die "card '$c' is already listed ($email)."
    [[ $e =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] ||
        die "'$e' doesn't look like an email address."
    [[ $l =~ ^[0-9]{4}$ ]] || die "LAST4 must be exactly 4 digits, not '$l'."
    if [ "$d" != - ]; then
        if ! [[ $d =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] ||
            [ "$(date -d "$d" +%F 2>/dev/null)" != "$d" ]; then
            die "ENDS must be a date as YYYY-MM-DD, not '$d'."
        fi
    fi
    mkdir -p "$config_dir" || die "could not make $config_dir."
    if [ ! -f "$accounts" ]; then
        (
            umask 077
            printf '# run_claude cards (see run_claude --help).\n'
            printf '# %-10s %-32s %-6s %s\n' card email last4 "plan ends"
        ) >"$accounts" || die "could not write $accounts."
    fi
    chmod 600 "$accounts"
    printf '%-12s %-32s %-6s %s\n' "$c" "$e" "$l" "$d" >>"$accounts" ||
        die "could not write $accounts."
    setup_dir "$(card_dir "$c")"
    echo "run_claude: added $c ($e, card ...$l)."
    echo "run_claude: next: run_claude $c login"
}

cmd_remove() {
    [ $# -eq 1 ] || die "usage: run_claude remove CARD"
    local c=${1,,} dir answer name tmp
    lookup "$c" || die "card '$c' is not listed.  Cards: $(cards | tr '\n' ' ')"
    dir=$(card_dir "$c")
    case $dir in
        "$HOME"/.claude-?*) ;;
        *) die "refusing to remove $dir." ;;
    esac
    echo "run_claude: remove card $c ($email, card ...$last4)?"
    echo "  It is signed out, and its own files in $dir are deleted:"
    if [ -d "$dir" ]; then
        find "$dir" -mindepth 1 -maxdepth 1 ! -type l -printf '    %f\n'
    fi
    echo "  The shared ones (${shared_names[*]}) stay in $shared/."
    read -r -p "Type yes to remove it: " answer
    [ "$answer" = yes ] || die "stopped; nothing removed."
    if [ -d "$dir" ]; then
        CLAUDE_CONFIG_DIR=$dir "$claude_bin" auth logout >/dev/null 2>&1
        for name in "${shared_names[@]}"; do
            [ -L "$dir/$name" ] && rm "$dir/$name"
        done
        rm -rf -- "$dir" || die "could not delete $dir."
    fi
    tmp=$(mktemp "$accounts.XXXX") || die "could not update $accounts."
    if ! awk -v c="$c" '!($1 !~ /^#/ && tolower($1) == c)' "$accounts" \
        >"$tmp" || ! chmod 600 "$tmp" || ! mv "$tmp" "$accounts"; then
        rm -f "$tmp"
        die "could not update $accounts."
    fi
    echo "run_claude: removed $c."
}

# `run_claude mirror HOST [status | push | pull]`: keep the AI
# context (the admin folder, the mirror folders, Claude's memory and
# past sessions for this folder) the same on this machine and HOST, so
# that work can carry on from either one.  The folders are at the same
# place under each home.  Each machine remembers, per folder, what both
# copies looked like after the last sync with the other; so a sync can
# tell which side has changed since, and copies that way.  If both have,
# it stops: `push` (this machine's copy wins) or `pull` (HOST's wins)
# settles it.  Claude's folder for this admin folder (memory, and a new
# file per session, made on whichever machine ran it) and the
# transcripts are only merged: new and newer files go both ways, and
# nothing is deleted.
# Lines "KEY VALUE" of the config file for KEY.
setting() { awk -v k="$1" '$1 == k { print $2 }' "$settings" 2>/dev/null; }
admin_rel=$(setting admin | tail -1)
mapfile -t mirror_roots < <(setting admin | tail -1; setting mirror)
# Claude Code keeps a folder's sessions and memory in ~/.claude/projects/,
# named after the folder's full path with each character other than a
# letter or digit made a `-`.
claude_project=$HOME/$admin_rel
claude_project=${claude_project//[^A-Za-z0-9]/-}
mirror_merge_roots=(.claude_transcripts)
[ -n "$admin_rel" ] && mirror_merge_roots=(".claude/projects/$claude_project" "${mirror_merge_roots[@]}")
need_admin() {
    [ -n "$admin_rel" ] || die "no admin folder set: add a line 'admin PATH' to $settings."
}
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10)
me=${RUN_CLAUDE_HOSTNAME:-$(hostname)}   # (RUN_CLAUDE_HOSTNAME: for --test)

# These three also run on HOST (sent by mirror_remote), so they use only
# their arguments and $HOME.
# A short checksum of folder $HOME/$1 (the names and contents of its
# files, and its links), or "none" if it is missing.  Times are left
# out: a file rewritten unchanged (as aic does) is not a change.
mirror_manifest() {
    local d=$HOME/$1
    [ -d "$d" ] || { echo none; return 0; }
    (
        cd "$d" || exit 1
        {
            find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
            find . -type l -printf 'l\t%P\t%l\n' | LC_ALL=C sort
        } | sha256sum | cut -c1-16
    )
}
# The checksum recorded for peer $1, folder $2, at the last sync.
mirror_state_get() {
    awk -v p="$1" -v r="$2" '$1 == p && $2 == r { print $3 }' \
        "$HOME/.config/run_claude/mirror_state" 2>/dev/null
}
# Record checksum $3 for peer $1, folder $2.
mirror_state_set() {
    local f=$HOME/.config/run_claude/mirror_state
    mkdir -p "${f%/*}" || return 1
    {
        awk -v p="$1" -v r="$2" '!($1 == p && $2 == r)' "$f" 2>/dev/null
        echo "$1 $2 $3"
    } >"$f.new" && mv "$f.new" "$f"
}
# Run shell commands $2 on host $1, with the three functions above.
mirror_remote() {
    # shellcheck disable=SC2029  # (the functions are meant to go to $1)
    ssh "${ssh_opts[@]}" "$1" \
        "$(declare -f mirror_manifest mirror_state_get mirror_state_set); $2"
}

cmd_mirror() {
    local host=${1-} mode=${2:-sync}
    [ -n "$host" ] || die "usage: run_claude mirror HOST [status | push | pull]"
    case $mode in sync | status | push | pull) ;;
        *) die "usage: run_claude mirror HOST [status | push | pull]" ;;
    esac
    need_admin
    local peer
    peer=$(ssh "${ssh_opts[@]}" "$host" 'echo "${RUN_CLAUDE_HOSTNAME:-$(hostname)}"') ||
        die "can't reach $host with ssh."
    [ "$peer" != "$me" ] || die "$host is this machine ($me)."
    local root here there rec rec_there what bad=0 q
    for root in "${mirror_roots[@]}"; do
        q=$(printf %q "$root")
        here=$(mirror_manifest "$root")
        there=$(mirror_remote "$host" "mirror_manifest $q") ||
            die "can't read $root on $host."
        rec=$(mirror_state_get "$peer" "$root")
        rec_there=$(mirror_remote "$host" "mirror_state_get $(printf %q "$me") $q")
        [ "$rec" = "$rec_there" ] || rec=   # (records disagree: unknown)
        if [ "$here" = "$there" ]; then
            what=same
        elif [ "$here" = none ]; then
            what=pull
        elif [ "$there" = none ]; then
            what=push
        elif [ -n "$rec" ] && [ "$here" = "$rec" ]; then
            what=pull             # Only $host's copy changed.
        elif [ -n "$rec" ] && [ "$there" = "$rec" ]; then
            what=push             # Only this one changed.
        else
            what=both
        fi
        case $mode in push | pull) [ $what = same ] || what=$mode ;; esac
        if [ "$mode" = status ]; then
            case $what in
                same) echo "same:          ~/$root" ;;
                push) echo "newer here:    ~/$root" ;;
                pull) echo "newer on $peer: ~/$root" ;;
                both) echo "CHANGED ON BOTH: ~/$root" ;;
            esac
            continue
        fi
        case $what in
            push)
                echo "run_claude: ~/$root: $me -> $peer"
                rsync -ac --delete --mkpath -e "ssh ${ssh_opts[*]}" \
                    "$HOME/$root/" "$host:$root/" || die "copying $root failed."
                ;;
            pull)
                echo "run_claude: ~/$root: $peer -> $me"
                mkdir -p "$HOME/$root"
                rsync -ac --delete -e "ssh ${ssh_opts[*]}" \
                    "$host:$root/" "$HOME/$root/" || die "copying $root failed."
                ;;
            both)
                echo "run_claude: ~/$root changed on both $me and $peer since" \
                    "the last sync; nothing copied.  Look, then settle it with" \
                    "run_claude mirror $host push (this copy wins) or pull" \
                    "($peer's wins)." >&2
                bad=1
                continue
                ;;
        esac
        here=$(mirror_manifest "$root")
        there=$(mirror_remote "$host" "mirror_manifest $q")
        [ "$here" = "$there" ] || die "~/$root still differs after copying."
        mirror_state_set "$peer" "$root" "$here"
        mirror_remote "$host" "mirror_state_set $(printf %q "$me") $q $here" ||
            die "could not record the sync on $host."
    done
    [ "$mode" = status ] && return 0
    for root in "${mirror_merge_roots[@]}"; do
        mkdir -p "$HOME/$root"
        if ! rsync -a --update --mkpath -e "ssh ${ssh_opts[*]}" \
            "$HOME/$root/" "$host:$root/" ||
            ! rsync -a --update -e "ssh ${ssh_opts[*]}" \
                "$host:$root/" "$HOME/$root/"; then
            die "merging $root failed."
        fi
    done
    [ $bad = 0 ] || exit 1
    echo "run_claude: $me and $peer have the same AI context."
}

# `run_claude CARD target NAME [--test]`: from this machine
# (CONTROLLER), take charge of laptop NAME (TARGET), for example to
# upgrade it.  `ssh target` is made to reach TARGET:
# * its own system, if `ssh NAME` answers (the AI context is synced
#   first with `run_claude mirror`); or else
# * the Kubuntu USB drive ("Try Kubuntu") booted on it: this machine
#   serves target_script on port $target_port, and there the user types
#   only `nc CONTROLLER.local PORT | sudo bash`.  The script installs an
#   SSH server that lets in only this machine's key, mounts TARGET's own
#   disk read only at /mnt/laptop, and reports back on port
#   $target_port+1.
# Then Claude starts in this machine's copy of the admin folder, told
# where things stand (Next_Step.md).  For --test runs:
# RUN_CLAUDE_TARGET_PORT, RUN_CLAUDE_TARGET_SSH=HOST:PORT (where the
# USB drive's `ssh target` goes) and RUN_CLAUDE_TARGET_NO_CLAUDE=1 (print
# Claude's first message instead of starting it).
target_port=${RUN_CLAUDE_TARGET_PORT:-4444}

# The script run on the USB drive, as root.  Everything is in main(),
# which bash reads whole before running, so nothing it runs can eat the
# rest of the script from the pipe.  CONTROLLER_NAME, CONTROLLER_IP,
# BACK_PORT and CONTROLLER_KEY are set in front of it.
target_script() {
    cat <<'EOF'
main() {
    set -u
    local user=${SUDO_USER:-kubuntu}
    local home log=/tmp/target_setup.log
    home=$(getent passwd "$user" | cut -d: -f6)
    : >"$log"

    # The `nc` that fed this script keeps reading the keyboard after the
    # script has arrived; end it so that Konsole gets its prompt back.
    end_nc() { pkill -x -u "$user" nc >>"$log" 2>&1; }
    say() { printf '\n=== %s\n' "$*"; }
    tell_controller() {
        printf '%s\n' "$@" | nc -N -w 10 "$CONTROLLER_IP" "$BACK_PORT" >/dev/null 2>&1
    }
    fail() {
        printf '\n*** FAILED: %s\n' "$*"
        [ -s "$log" ] && { echo "--- last lines of $log:"; tail -n 15 "$log"; }
        tell_controller "FAIL $*" || true
        end_nc
        exit 1
    }

    [ "$(id -u)" = 0 ] || fail "needs sudo: nc $CONTROLLER_NAME.local PORT | sudo bash"
    [ -n "$home" ] || fail "no home folder for user $user"

    say "1/5 Network"
    for _ in $(seq 30); do
        getent hosts archive.ubuntu.com >/dev/null && break
        sleep 2
    done
    getent hosts archive.ubuntu.com >/dev/null ||
        fail "no network (can't find archive.ubuntu.com)"
    echo "OK"

    say "2/5 Installing the SSH server (1 to 3 minutes)"
    if ! command -v sshd >/dev/null; then
        DEBIAN_FRONTEND=noninteractive apt-get -q update >>"$log" 2>&1 ||
            fail "apt-get update"
        DEBIAN_FRONTEND=noninteractive apt-get -q -y install openssh-server \
            >>"$log" 2>&1 || fail "apt-get install openssh-server"
    fi
    printf '%s\n' "PasswordAuthentication no" "KbdInteractiveAuthentication no" \
        >/etc/ssh/sshd_config.d/10-key-only.conf
    systemctl restart ssh.socket >>"$log" 2>&1 || systemctl restart ssh >>"$log" 2>&1
    for _ in $(seq 10); do
        ss -Htln 'sport = :22' | grep -q . && break
        sleep 1
    done
    ss -Htln 'sport = :22' | grep -q . || fail "SSH server is not listening"
    echo "OK"

    say "3/5 Letting $CONTROLLER_NAME in"
    install -d -m 700 -o "$user" -g "$user" "$home/.ssh"
    printf '%s\n' "$CONTROLLER_KEY" >"$home/.ssh/authorized_keys"
    chown "$user:$user" "$home/.ssh/authorized_keys"
    chmod 600 "$home/.ssh/authorized_keys"
    echo "OK"

    # The laptop's own system: a partition on a disk that is not USB (so
    # not this USB drive or the backup drive) holding /etc/os-release and
    # /home.
    say "4/5 Laptop disk (read only)"
    local disk="not found" part fs parent tran
    mkdir -p /mnt/laptop
    if mountpoint -q /mnt/laptop; then
        disk="mounted $(findmnt -n -o SOURCE /mnt/laptop)"
    else
        while read -r part fs parent; do
            case $fs in ext4 | btrfs | xfs) ;; *) continue ;; esac
            tran=$(lsblk -dno TRAN "/dev/$parent" 2>/dev/null)
            [ "$tran" = usb ] && continue
            mount -o ro "$part" /mnt/laptop >>"$log" 2>&1 || continue
            if [ -e /mnt/laptop/etc/os-release ] && [ -d /mnt/laptop/home ]; then
                disk="mounted $part"
                break
            fi
            umount /mnt/laptop
        done < <(lsblk -rno PATH,FSTYPE,PKNAME | awk 'NF == 3')
    fi
    echo "$disk"

    say "5/5 Telling $CONTROLLER_NAME"
    local addr
    addr=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
    [ -n "$addr" ] || fail "can't find this session's address"
    tell_controller "OK $user $addr" "$disk" ||
        fail "can't reach $CONTROLLER_NAME at $CONTROLLER_IP port $BACK_PORT (is run_claude CARD target waiting?)"
    echo "OK"

    printf '\n%s\n%s\n%s\n\n' \
        "################################################" \
        "  Done ($user@$addr).  Now go to $CONTROLLER_NAME." \
        "################################################"
    end_nc
}

main </dev/null
EOF
}

# Write ~/.ssh/target.conf: `Host target` with the given HostName, Port,
# User and key, plus any extra lines.
write_target_conf() {
    local host=$1 port=$2 user=$3 key=$4
    shift 4
    {
        echo "# Written by run_claude CARD target, $(date '+%F %T'); replaced each time."
        echo "Host target"
        echo "    HostName $host"
        echo "    Port $port"
        echo "    User $user"
        echo "    IdentityFile $key"
        echo "    IdentitiesOnly yes"
        printf '    %s\n' "$@"
    } >"$ssh_dir/target.conf"
    chmod 600 "$ssh_dir/target.conf"
}

# Wait for the USB drive's one line; set drive_user, drive_addr, disk.
serve_drive() {
    local back_port=$((target_port + 1)) name my_ip
    name=$me
    my_ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
    [ -n "$my_ip" ] || die "can't find this machine's network address."
    command -v nc >/dev/null || die "nc is not installed (sudo apt install netcat-openbsd)."
    local payload answer server=
    payload=$(mktemp) answer=$(mktemp)
    stop_server() {
        [ -n "$server" ] || return 0
        kill -- -"$server" 2>/dev/null   # The loop and its nc, together.
        wait "$server" 2>/dev/null
        server=
    }
    trap 'stop_server; rm -f "$payload" "$answer"' EXIT
    {
        printf 'CONTROLLER_NAME=%q CONTROLLER_IP=%q BACK_PORT=%q\n' "$name" "$my_ip" "$back_port"
        printf 'CONTROLLER_KEY=%q\n' "$(cat "$key.pub")"
        target_script
    } >"$payload"

    # Serve the script to every caller (a mistyped first try is harmless),
    # in a process group of its own so that stop_server ends it all.
    # shellcheck disable=SC2016
    setsid bash -c 'while :; do nc -l -N "$1" <"$2" >/dev/null 2>&1; done' \
        serve "$target_port" "$payload" 2>/dev/null &
    server=$!

    cat <<EOF

$target_name's own system doesn't answer ssh.  If it is booted from the
Kubuntu USB drive ("Try Kubuntu"), open Konsole there (Ctrl+Alt+T) and
type this one line:

    nc $name.local $target_port | sudo bash

(If it says $name.local is unknown:  nc $my_ip $target_port | sudo bash)

Waiting for the USB drive (Ctrl+C gives up) ...
EOF
    nc -l "$back_port" >"$answer" || die "listening on port $back_port failed."
    stop_server
    local status
    read -r status drive_user drive_addr <"$answer"
    disk=$(sed -n 2p "$answer")
    case $status in
        OK) ;;
        FAIL) die "the USB drive reported: $(cut -d' ' -f2- "$answer")" ;;
        *) die "odd answer from the USB drive: $(cat "$answer")" ;;
    esac
    rm -f "$payload" "$answer"
    trap - EXIT
    echo "The USB drive reports: $drive_user@$drive_addr, laptop disk $disk."
}

cmd_target() {
    local test=no
    target_name=
    while [ $# -gt 0 ]; do
        case $1 in
            --test) test=yes ;;
            -*) die "usage: run_claude CARD target NAME [--test]" ;;
            *)
                [ -z "$target_name" ] ||
                    die "usage: run_claude CARD target NAME [--test]"
                target_name=$1
                ;;
        esac
        shift
    done
    [ -n "$target_name" ] || die "usage: run_claude CARD target NAME [--test]"
    need_admin
    [ "${target_name,,}" != "${me,,}" ] ||
        die "$target_name is this machine; run this on the other one (CONTROLLER)."
    ssh_dir=$HOME/.ssh
    for key in "$ssh_dir"/id_ed25519 "$ssh_dir"/id_ecdsa "$ssh_dir"/id_rsa ""; do
        [ -n "$key" ] && [ -r "$key" ] && [ -r "$key.pub" ] && break
    done
    [ -n "$key" ] || die "no SSH key in $ssh_dir (make one: ssh-keygen -t ed25519)."

    # `ssh target` needs `Include target.conf` at the top of ~/.ssh/config.
    local config=$ssh_dir/config
    if ! grep -qx 'Include target.conf' "$config" 2>/dev/null; then
        [ -e "$config" ] && cp -p "$config" "$config.before-target-$today"
        { echo "Include target.conf"; echo; cat "$config" 2>/dev/null || :; } >"$config.new" &&
            mv "$config.new" "$config"
        chmod 600 "$config"
    fi

    local how warn=
    if ssh "${ssh_opts[@]}" -o ConnectTimeout=5 "$target_name" true 2>/dev/null; then
        # Its own system: `target` is another name for $target_name.
        local h p u i
        h=$(ssh -G "$target_name" | awk '$1 == "hostname" { print $2; exit }')
        p=$(ssh -G "$target_name" | awk '$1 == "port" { print $2; exit }')
        u=$(ssh -G "$target_name" | awk '$1 == "user" { print $2; exit }')
        i=$(ssh -G "$target_name" | awk '$1 == "identityfile" { print $2 }' |
            while read -r f; do
                f=${f/#\~/$HOME}
                [ -r "$f" ] && { echo "$f"; break; }
            done)
        write_target_conf "$h" "$p" "$u" "${i:-$key}"
        ssh "${ssh_opts[@]}" target true || die "\`ssh target\` failed; see $ssh_dir/target.conf"
        echo "\`ssh target\` reaches $target_name's own system ($u@$h)."
        how="own system (user $u"
        if ssh "${ssh_opts[@]}" target sudo -n true 2>/dev/null; then
            how="$how; sudo there needs no password)"
        else
            how="$how)"
            warn="sudo on $target_name asks for a password"
        fi
        ssh "${ssh_opts[@]}" target command -v tmux >/dev/null 2>&1 ||
            warn="${warn:+$warn; }tmux is not installed on $target_name"
        cmd_mirror target || die "the AI context could not be synced; see above."
    else
        local drive_user drive_addr disk host port=22
        serve_drive
        host=$drive_addr
        if [ -n "${RUN_CLAUDE_TARGET_SSH-}" ]; then
            host=${RUN_CLAUDE_TARGET_SSH%:*} port=${RUN_CLAUDE_TARGET_SSH##*:}
        fi
        write_target_conf "$host" "$port" "$drive_user" "$key" \
            "StrictHostKeyChecking no" "UserKnownHostsFile /dev/null" "LogLevel ERROR"
        ssh "${ssh_opts[@]}" target true || die "\`ssh target\` failed; see $ssh_dir/target.conf"
        echo "\`ssh target\` reaches the USB drive session."
        how="session on the Kubuntu USB drive (\"Try Kubuntu\", user $drive_user; sudo \
there needs no password; it forgets everything at shutdown).  Its own \
disk: $disk, at /mnt/laptop, read only, so the AI context was not synced: \
$target_name's copy is at /mnt/laptop$HOME/$admin_rel"
    fi
    [ -n "$warn" ] && echo "run_claude: WARNING: $warn." >&2

    local admin=$HOME/$admin_rel next
    [ -d "$admin" ] || die "no $admin here (run: run_claude mirror $target_name)."
    next=$(grep -m1 '^Next:' "$admin/Next_Step.md" 2>/dev/null)
    [ -n "$next" ] || next="Next: (no Next_Step.md; ask the user)"
    echo "$next"

    local prompt="You are Claude on CONTROLLER ($me), in charge of the \
work on TARGET ($target_name).  \`ssh target\` reaches \
TARGET's $how.  You are in this machine's copy of the admin folder.  \
The environment variables UPGRADE_TARGET and UPGRADE_CONTROLLER hold \
these two names.  Before anything else, read Next_Step.md (and the \
briefing it names, if any).  $next"
    [ -n "$warn" ] && prompt="$prompt  run_claude warned: $warn."
    if [ $test = yes ]; then
        prompt="$prompt  This is only a test: run \`ssh target \
'hostname; whoami; sudo -n true && echo sudo-ok; command -v tmux'\` (and, \
on the USB drive, \`ssh target findmnt /mnt/laptop\`), tell me what they \
print, and do not start the next step."
    fi
    export UPGRADE_TARGET=$target_name UPGRADE_CONTROLLER=$me
    if [ -n "${RUN_CLAUDE_TARGET_NO_CLAUDE-}" ]; then
        printf '\nWould start Claude in %s, with UPGRADE_TARGET=%s and UPGRADE_CONTROLLER=%s, and:\n%s\n' \
            "$admin" "$UPGRADE_TARGET" "$UPGRADE_CONTROLLER" "$prompt"
        return 0
    fi
    cd "$admin" || die "can't go to $admin."
    exec "$claude_bin" "$prompt"
}

# --test: run this script against a throwaway home folder, with stand-ins
# for Claude Code, Firefox and xclip.  Nothing real is touched.
run_tests() {
    local t pass=0 fail=0 out status
    t=$(mktemp -d) || die "could not make a test folder."
    mkdir -p "$t/home/.local/bin" "$t/bin"

    # Stand-in Claude Code: `auth login` "signs in" as the --email address
    # (or FAKE_LOGIN_AS), calling the BROWSER as the real one does.
    cat >"$t/home/.local/bin/claude" <<'EOF'
#!/bin/bash
cfg=${CLAUDE_CONFIG_DIR:?CLAUDE_CONFIG_DIR not set}
case "${1-} ${2-}" in
    "auth login")
        shift 2
        email=
        while [ $# -gt 0 ]; do [ "$1" = --email ] && email=$2; shift; done
        "$BROWSER" "https://claude.test/oauth?login_hint=$email" || exit 1
        printf '{"oauthAccount": {"emailAddress": "%s", "subscriptionCreatedAt": "%s"}}\n' \
            "${FAKE_LOGIN_AS:-$email}" "${FAKE_START:-2026-09-16T12:00:00Z}" \
            >"$cfg/.claude.json"
        ;;
    "auth logout") rm -f "$cfg/.claude.json"; echo "fake: logged out" ;;
    "auth status")
        if [ "${3-}" = --text ]; then
            echo "fake: status of $cfg"
        elif [ -f "$cfg/.claude.json" ]; then
            printf '{"loggedIn": true, "subscriptionType": "%s"}\n' \
                "${FAKE_PLAN:-pro}"
        else
            echo '{"loggedIn": false}'
        fi
        ;;
    *) echo "fake claude: cfg=$cfg args=$*" ;;
esac
EOF
    # shellcheck disable=SC2016  # (expanded by the stand-ins, not here)
    printf '#!/bin/sh\necho "firefox $*" >>"$RC_TEST_DIR/firefox.log"\n' \
        >"$t/bin/firefox"
    # shellcheck disable=SC2016
    printf '#!/bin/sh\ncat >"$RC_TEST_DIR/clipboard"\n' >"$t/bin/xclip"
    chmod +x "$t/home/.local/bin/claude" "$t/bin/firefox" "$t/bin/xclip"

    local h=$t/home
    # rc WANT_STATUS PATTERN ARGS...: run this script; check the exit status,
    # and that the output matches PATTERN (grep -E, across lines).  Input
    # from $T_IN.
    rc() {
        local want=$1 pattern=$2
        shift 2
        out=$(env -u CLAUDE_CONFIG_DIR -u WAYLAND_DISPLAY \
            -u RUN_CLAUDE_PRIVATE_BROWSER -u XDG_CONFIG_HOME \
            HOME="$h" PATH="$t/bin:$PATH" RC_TEST_DIR="$t" \
            TZ=UTC RUN_CLAUDE_TODAY="${T_TODAY:-2026-11-26}" \
            RUN_CLAUDE_HOSTNAME=controller \
            "$self" "$@" <<<"${T_IN-}" 2>&1)
        status=$?
        if [ "$status" -eq "$want" ] && grep -Ezq -- "$pattern" <<<"$out"; then
            pass=$((pass + 1))
            echo "ok    run_claude $*"
        else
            fail=$((fail + 1))
            echo "FAIL  run_claude $*  (exit $status, wanted $want;" \
                "output should match: $pattern)"
            printf '        %s\n' "${out//$'\n'/$'\n'        }"
        fi
    }
    # is NAME COMMAND...: check that COMMAND succeeds.
    is() {
        local name=$1
        shift
        if "$@"; then
            pass=$((pass + 1))
            echo "ok    $name"
        else
            fail=$((fail + 1))
            echo "FAIL  $name"
        fi
    }

    echo "Testing $self in $t"
    rc 0 '^usage:'
    rc 0 'Managing cards' --help
    rc 0 'Managing cards' -H
    rc 1 'unknown card' blue
    rc 0 'no cards yet' list
    rc 1 '4 digits' add blue v@example.com 12a4
    rc 1 '4 digits' add blue v@example.com 123
    rc 1 'email address' add blue not-an-email 1357
    rc 1 'command word' add list v@example.com 1357
    rc 1 'card name' add 9lives v@example.com 1357
    rc 1 'YYYY-MM-DD' add blue v@example.com 1357 2026-13-45
    rc 1 'usage: run_claude add' add blue v@example.com
    rc 0 'next: run_claude blue login' add blue v@example.com 1357
    is "accounts file is private (600)" \
        [ "$(stat -c %a "$h/.config/run_claude/accounts")" = 600 ]
    local name
    for name in projects skills settings.json history.jsonl; do
        is "blue folder links the shared $name" [ -L "$h/.claude-blue/$name" ]
    done
    rc 1 'already listed' add Blue other@example.com 1111
    rc 0 'added green' add green d@example.com 2468 2099-12-31
    rc 0 'blue +v@example.com +\.\.\.1357 +- +- +- +no' list
    rc 0 'green +d@example.com +\.\.\.2468 +- +ends +2099-12-31 +no' list
    rc 0 "not signed in yet.*fake claude: cfg=$h/.claude-blue args=[[:space:]]*$" blue
    rc 0 "cfg=$h/.claude-blue args=--continue" BLUE --continue
    rc 0 "'v@example.com' is in the copy/paste buffer.*close every other Firefox private window.*signed in to v@example.com" \
        blue login
    is "login opened a private window with the email" \
        grep -q -- '--private-window https://claude.test/oauth?login_hint=v@example.com' \
        "$t/firefox.log"
    is "login put the email in the clipboard" \
        [ "$(cat "$t/clipboard")" = v@example.com ]
    rc 0 'signed in to v@example.com \(pro plan, renews on 2026-12-16\)\.' blue
    T_TODAY=2026-12-16 rc 0 'renews on 2026-12-16\)' blue
    T_TODAY=2026-12-17 rc 0 'renews on 2027-01-16\)' blue
    rc 0 'blue +v@example.com +\.\.\.1357 +pro +renews +2026-12-16 +yes' list
    export FAKE_PLAN=free
    rc 0 "signed in to v@example.com \\(free plan\\).*plan is now 'free'" blue
    rc 0 'blue +v@example.com +\.\.\.1357 +free +- +- +yes' list
    unset FAKE_PLAN
    rc 0 'added ender' add ender e@example.com 7777 2099-12-31
    rc 0 'signed in to e@example.com \(pro plan, ends on 2099-12-31\)\.' \
        ender login
    rc 0 'ender +e@example.com +\.\.\.7777 +pro +ends +2099-12-31 +yes' list
    rc 0 'added jan' add jan j@example.com 5555
    export FAKE_START=2026-01-31T20:00:00Z
    rc 0 'signed in to j@example.com' jan login
    unset FAKE_START
    T_TODAY=2026-02-10 rc 0 'renews on 2026-02-28\)' jan
    T_TODAY=2026-03-01 rc 0 'renews on 2026-03-31\)' jan
    export FAKE_LOGIN_AS=v@example.com
    rc 1 'WARNING: this folder is signed in to v@example.com, not d@example.com' \
        green login
    unset FAKE_LOGIN_AS
    rc 0 'WRONG: v@example.com' list
    rc 0 'fake: status of' green status
    rc 0 'logged out' green logout
    rc 0 'not signed in yet' green
    rc 0 'added old' add old o@example.com 1234 2000-01-01
    rc 0 'plan ended on 2000-01-01' old
    echo "made by test" >"$h/.claude-blue/projects/shared-test"
    is "a card's projects/ is the shared one" \
        [ -f "$h/.claude/projects/shared-test" ]
    # A stand-in ssh: hosts in $RC_SSH_DOWN don't answer; `-G` prints a
    # config; anything else runs here, in the stand-in remote home
    # $t/remote (as machine "remote").
    mkdir -p "$h/.ssh" "$t/remote"
    echo "fake private key" >"$h/.ssh/id_ed25519"
    echo "ssh-ed25519 AAAAfake test@controller" >"$h/.ssh/id_ed25519.pub"
    cat >"$t/bin/ssh" <<'EOF'
#!/bin/bash
echo "ssh $*" >>"$RC_TEST_DIR/ssh.log"
g=no
while [ $# -gt 0 ]; do
    case $1 in
        -o | -i | -p | -l | -F) shift 2 ;;
        -G) g=yes; shift ;;
        -*) shift ;;
        *) break ;;
    esac
done
host=$1
shift
if [ $g = yes ]; then
    printf 'hostname %s.local\nuser tester\nport 22\nidentityfile ~/.ssh/id_ed25519\n' "$host"
    exit 0
fi
case " ${RC_SSH_DOWN-} " in
    *" $host "*) echo "ssh: connect to host $host port 22: refused" >&2; exit 255 ;;
esac
case "$*" in
    "sudo -n true") [ -n "${RC_SUDO_OK-}" ]; exit ;;
    "command -v tmux") [ -n "${RC_TMUX_OK-}" ]; exit ;;
esac
cd "$RC_TEST_DIR/remote" || exit 1
HOME=$RC_TEST_DIR/remote RUN_CLAUDE_HOSTNAME=remote exec bash -c "$*"
EOF
    chmod +x "$t/bin/ssh"

    # mirror
    local r=$t/remote adm=notes/admin tools=src/tools
    local mem=$h/$adm
    mem=.claude/projects/${mem//[^A-Za-z0-9]/-}/memory
    rc 1 "no admin folder set" mirror laptop
    mkdir -p "$h/.config/run_claude"
    printf 'admin %s\nmirror %s\n' "$adm" "$tools" >"$h/.config/run_claude/config"
    mkdir -p "$h/$adm" "$h/$tools" "$h/$mem" \
        "$h/.claude_transcripts" "$r/.claude_transcripts"
    echo "notes" >"$h/$adm/a.md"
    echo "Next: U7 [CONTROLLER, Claude] Do the updates." >"$h/$adm/Next_Step.md"
    ln -s a.md "$h/$adm/link.md"
    echo "tool" >"$h/$tools/x.py"
    echo "memory" >"$h/$mem/m.md"
    echo "t1" >"$h/.claude_transcripts/t1.md"
    echo "t2" >"$r/.claude_transcripts/t2.md"
    rc 1 'usage: run_claude mirror' mirror
    rc 1 'usage: run_claude mirror' mirror laptop sideways
    RC_SSH_DOWN=laptop rc 1 "can't reach laptop" mirror laptop
    rc 0 "newer here: +~/$adm" mirror laptop status
    rc 0 "~/$adm: controller -> remote.*same AI context" mirror laptop
    is "mirror: copied a file" [ "$(cat "$r/$adm/a.md")" = notes ]
    is "mirror: copied a link" [ "$(readlink "$r/$adm/link.md")" = a.md ]
    is "mirror: copied memory" [ -f "$r/$mem/m.md" ]
    is "mirror: copied a mirror folder" [ -f "$r/$tools/x.py" ]
    is "mirror: transcripts merged there" [ -f "$r/.claude_transcripts/t1.md" ]
    is "mirror: transcripts merged here" [ -f "$h/.claude_transcripts/t2.md" ]
    rc 0 "same: +~/$adm" mirror laptop status
    echo "more here" >>"$h/$adm/a.md"
    rc 0 "~/$adm: controller -> remote" mirror laptop
    is "mirror: change here copied there" grep -q "more here" "$r/$adm/a.md"
    echo "more there" >>"$r/$adm/a.md"
    rm "$r/$adm/link.md"
    echo "session there" >"$r/$mem/s2.jsonl"
    echo "session here" >"$h/$mem/s1.jsonl"
    rc 0 "~/$adm: remote -> controller" mirror laptop
    is "mirror: change there copied here" grep -q "more there" "$h/$adm/a.md"
    is "mirror: deletion there copied here" [ ! -L "$h/$adm/link.md" ]
    is "mirror: sessions merged here" [ -f "$h/$mem/s2.jsonl" ]
    is "mirror: sessions merged there" [ -f "$r/$mem/s1.jsonl" ]
    echo "local edit" >>"$h/$adm/a.md"
    echo "remote edit" >>"$r/$adm/a.md"
    rc 1 "~/$adm changed on both controller and remote" mirror laptop
    is "mirror: a clash copies nothing" \
        bash -c "! grep -q 'local edit' '$r/$adm/a.md'"
    rc 0 "CHANGED ON BOTH: ~/$adm" mirror laptop status
    rc 0 "~/$adm: controller -> remote.*same AI context" mirror laptop push
    is "mirror: push settled the clash" grep -q "local edit" "$r/$adm/a.md"
    rc 0 "same: +~/$adm" mirror laptop status

    # target, own system
    rc 1 'usage: run_claude CARD target' blue target
    rc 1 'usage: run_claude CARD target' blue target laptop --bogus
    rc 1 'is this machine' blue target controller
    echo "Next: U8 [CONTROLLER, Claude] Reboot TARGET." >"$r/$adm/Next_Step.md"
    local want="reaches laptop.s own system \(tester@laptop\.local\).*"
    want+="~/$adm: remote -> controller.*same AI context.*"
    want+="WARNING: tmux is not installed on laptop.*Next: U8.*"
    want+="Would start Claude in [^ ]*/$adm, with UPGRADE_TARGET=laptop and "
    want+="UPGRADE_CONTROLLER=controller, and:.*own system \(user tester; "
    want+="sudo there needs no password\).*Next: U8.*only a test: "
    RC_SUDO_OK=1 RUN_CLAUDE_TARGET_NO_CLAUDE=1 rc 0 "$want" blue target laptop --test
    is "target: ~/.ssh/config includes target.conf" \
        grep -qx 'Include target.conf' "$h/.ssh/config"
    is "target: target.conf points at its own system" \
        grep -q 'HostName laptop.local' "$h/.ssh/target.conf"
    RC_TMUX_OK=1 RUN_CLAUDE_TARGET_NO_CLAUDE=1 \
        rc 0 'WARNING: sudo on laptop asks for a password' blue target laptop

    # target, the USB drive: a stand-in drive fetches the script and answers.
    local port=$((40000 + RANDOM % 20000))
    (
        for _ in $(seq 50); do
            timeout 5 nc -d 127.0.0.1 "$port" >"$t/payload" 2>/dev/null &&
                [ -s "$t/payload" ] && break
            sleep 0.2
        done
        for _ in $(seq 50); do
            printf 'OK kubuntu 10.9.8.7\nmounted /dev/fake2\n' |
                nc -N 127.0.0.1 $((port + 1)) 2>/dev/null && break
            sleep 0.2
        done
    ) &
    want="doesn't answer ssh.*nc [^ ]+\.local $port \| sudo bash.*"
    want+="The USB drive reports: kubuntu@10\.9\.8\.7, laptop disk mounted "
    want+="/dev/fake2\..*reaches the USB drive session.*Next: U8.*"
    want+="Kubuntu USB drive.*not synced.*only a test: "
    RC_SSH_DOWN=laptop RUN_CLAUDE_TARGET_PORT=$port RUN_CLAUDE_TARGET_NO_CLAUDE=1 \
        rc 0 "$want" blue target laptop --test
    wait
    is "target: the script sent is valid bash" bash -n "$t/payload"
    is "target: the script carries CONTROLLER's key" grep -q AAAAfake "$t/payload"
    is "target: target.conf points at the USB drive" \
        grep -q 'HostName 10.9.8.7' "$h/.ssh/target.conf"
    is "target: nothing left listening on port $port" \
        bash -c "! ss -Htln 'sport = :$port' | grep -q ."

    T_IN=no rc 1 'stopped; nothing removed' remove green
    is "green folder kept after 'no'" [ -d "$h/.claude-green" ]
    T_IN=yes rc 0 'removed green' remove green
    is "green folder deleted" [ ! -e "$h/.claude-green" ]
    is "shared files kept" [ -f "$h/.claude/projects/shared-test" ]
    rc 1 'unknown card' green
    rc 1 'not listed' remove green
    rc 0 'blue' list
    is "private-window opener runs firefox" \
        env RUN_CLAUDE_PRIVATE_BROWSER=1 PATH="$t/bin:$PATH" RC_TEST_DIR="$t" \
        "$self" https://example.com/x
    is "opener passed the address" \
        grep -q -- '--private-window https://example.com/x' "$t/firefox.log"

    rm -rf "$t"
    echo "$pass passed, $fail failed."
    [ "$fail" -eq 0 ]
}

# Main.
if [ $# -eq 0 ]; then
    show_help
    exit 0
fi
case ${1,,} in
    -h | --help | help) show_help; exit 0 ;;
    --test | test) run_tests; exit ;;
    list) shift; cmd_list "$@"; exit ;;
    add) shift; cmd_add "$@"; exit ;;
    remove) shift; cmd_remove "$@"; exit ;;
    mirror) shift; cmd_mirror "$@"; exit ;;
esac

card=${1,,}
shift
lookup "$card" ||
    die "unknown card '$card'.  Cards: $(cards | tr '\n' ' ')(run_claude --help)"
dir=$(card_dir "$card")
export CLAUDE_CONFIG_DIR=$dir
setup_dir "$dir"

if [ -n "$ends" ] && [ "$today" \> "$ends" ]; then
    echo "run_claude: the $card plan ended on $ends; it is free now and" \
        "Claude Code may refuse.  run_claude list shows the others." >&2
fi

echo "run_claude: $card account ($email, card ...$last4), settings in $dir"

case "${1-}" in
    login)
        if to_clipboard "$email"; then
            echo "run_claude: '$email' is in the copy/paste buffer."
        else
            echo "run_claude: could not use the copy/paste buffer" \
                "(install it with: sudo apt install xclip wl-clipboard)." >&2
        fi
        echo "run_claude: first close every other Firefox private window:" \
            "they all share one sign in, so an open one could sign this" \
            "card in to another account."
        echo "run_claude: opening claude.ai in a Firefox private window;" \
            "sign in there as $email, then Authorize."
        RUN_CLAUDE_PRIVATE_BROWSER=1 BROWSER=$self \
            "$claude_bin" auth login --claudeai --email "$email" ||
            die "sign in did not finish."
        check_account
        ;;
    status)
        check_account
        "$claude_bin" auth status --text
        ;;
    logout)
        "$claude_bin" auth logout
        ;;
    target)
        shift
        check_account
        cmd_target "$@"
        ;;
    *)
        check_account
        exec "$claude_bin" "$@"
        ;;
esac
