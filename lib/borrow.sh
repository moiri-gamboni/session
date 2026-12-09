# shellcheck shell=bash
# `session borrow on|off`: move one running session onto the primary config
# folder's login, or back to the folder it started on.
#
# SOURCED by `session` after lib/account.sh, and dispatched from the line after
# `account`'s, once the credential test below can call `session`'s
# acct_token_ok and lib/account.sh's acct_signin_ended.
#
# What makes the move possible is a borrow link: Claude Code is launched with
# CLAUDE_CONFIG_DIR naming <D>/cfg, a symbolic link, beside <D>/home, a second
# symbolic link to the folder the session started on that never moves. Claude
# Code reads its credentials and identity through the path it was given and
# resolves that path only to name the twin lock (borrow_locked), so repointing
# <D>/cfg with one rename moves the next request, the limits it reports and the
# status line onto the other folder without a restart (session_borrow_dir,
# lib/common.sh, recognises the layout). What the session read when it started,
# its settings included, stays in force after a move.
#
# Whatever launches Claude Code makes the link; this verb neither creates one
# nor removes one. A link removed under a live process makes Claude Code
# re-create the path as a real directory with no login, and a session that was
# not launched through a link has nothing to repoint, so the verb refuses it
# and says what to do.
#
# The state a session keeps in its config folder (its transcripts, the shell
# snapshots it restores, its tasks) has to be the same directory from both
# folders, or the session would find itself without its own history after the
# move: BORROW_SHARED names the entries, and `on` refuses while any of them
# differs. `off` is not tested the same way: the way home is the one move that
# must always work.
#
# Exit status: 0 moved or already there, 1 refused with nothing changed, 2 usage.

BORROW_SHARED="projects sessions plugins shell-snapshots session-env file-history paste-cache tasks plans .session-compact-off"

# Prints the folder's name as the status line tag shows it.
borrow_name() {  # PATH
  local r
  r=$(realpath_of "$1")
  printf '%s\n' "${r##*/}"
}

# What a session started without a borrow link is told: an editor extension's
# sessions never have one, and nor does one opened before its launcher made them.
borrow_no_link() {
  echo "session borrow: this session was not started through a borrow link, so its login cannot move. Close it and resume it from a launcher that makes one (README, \"Borrowing the primary folder's login\"); a session started by an editor extension cannot borrow" >&2
}

# Repoints D/cfg with one rename, so a reader never finds it missing: the new
# link is made beside it and moved over it. perl, because BSD mv has no -T. The
# link is made with -n: a leftover under the same name that points at a directory
# would otherwise have the new link made inside that directory, with success
# reported and the leftover moved over cfg.
borrow_repoint() {  # D TARGET
  local d="$1" tmp err
  tmp="$d/cfg.borrow.$$"
  err=$({ ln -sn "$2" "$tmp" && perl -e 'rename($ARGV[0], $ARGV[1]) or die "$!\n"' "$tmp" "$d/cfg"; } 2>&1) && return 0
  rm -f "$tmp"
  echo "session borrow: could not repoint $d/cfg: $err; nothing was changed" >&2
  return 1
}

borrow_unlock() {  # LOCK_DIRS_NEWLINE_SEPARATED
  local p
  while IFS= read -r p; do
    [ -z "$p" ] || acct_dir_unlock "$p"
  done <<<"$1"
}

# Repoints D/cfg under the locks Claude Code takes around its own credential and
# config writes, on the folder being left: the refresh lock, its twin beside the
# folder and the storage lock, in the order acct_swap takes them and for the same
# reason (lib/account.sh §7), then the one around a .claude.json save. A token
# renewal reads the refresh token, posts it, and stores the new pair only if the
# credentials file still holds the token it read. A repoint that lands between
# the read and the store makes the store compare against the other folder's file:
# the new pair is dropped and the login being left is signed out. A write that
# straddles the rename puts one folder's token or account into the other's file.
# The folder being left is the one locked because it is the one this session's
# own writers are in flight on. The verb names it by its resolved path, not by
# the link, so that releasing the locks after the rename addresses the same
# directories it took: the link names the other folder by then. Every lock is
# released on every way out, newest first.
borrow_locked() {  # D TARGET
  local d="$1" o l p rc held=""
  o=$(realpath_of "$d/cfg")
  for l in "$o/.oauth_refresh.lock:60" "$o.lock:60" "$o/.storage-write.lock:15" "$o/.claude.json.lock:60"; do
    p=${l%:*}
    acct_dir_lock "$p" "${l##*:}"; rc=$?
    # A lock that cannot be created (the folder is gone, or not ours to write,
    # or for the twin its parent is not) means nothing can be writing there, so
    # it is skipped: the way home must not be refused for a folder that has gone.
    # One that is held still refuses.
    [ "$rc" = 2 ] && continue
    if [ "$rc" != 0 ]; then
      borrow_unlock "$held"
      echo "session borrow: a token renewal or a credential write is under way in ${o##*/} ($p); nothing was changed, try again in a moment" >&2
      return 1
    fi
    held="$p
$held"
  done
  borrow_repoint "$d" "$2"; rc=$?
  borrow_unlock "$held"
  return $rc
}

borrow_on() {
  local d e creds missing=""
  if ! d=$(session_borrow_dir); then
    if [ "$SESSION_CFG" -ef "$SESSION_PRIMARY_CFG" ]; then
      echo "session borrow: this session is already on the primary config folder's login: nothing to borrow" >&2
    else
      borrow_no_link
    fi
    return 1
  fi
  if [ "$d/cfg" -ef "$SESSION_PRIMARY_CFG" ]; then
    echo "session: already spending from the primary config folder's login ($(borrow_name "$SESSION_PRIMARY_CFG"))"
    return 0
  fi
  creds="$SESSION_PRIMARY_CFG/.credentials.json"
  if ! acct_token_ok "$creds" || acct_signin_ended "$creds"; then
    echo "session borrow: the primary config folder has no usable file login (signed out, ended, or kept in a keychain): nothing was changed" >&2
    return 1
  fi
  for e in $BORROW_SHARED; do
    [ "$d/home/$e" -ef "$SESSION_PRIMARY_CFG/$e" ] || missing="$missing $e"
  done
  if [ -n "$missing" ]; then
    echo "session borrow: the two config folders do not share:$missing. A session moved now would leave that state behind; nothing was changed (README, \"Borrowing the primary folder's login\")" >&2
    return 1
  fi
  borrow_locked "$d" "$SESSION_PRIMARY_CFG" || return 1
  echo "session: this session now spends from the primary config folder's login ($(borrow_name "$SESSION_PRIMARY_CFG")). Limits, /status, /login, /logout and session account act there, and the conversation is sent under that login's organisation. Its claude.ai connectors are left as they are (no reload). /return-login brings it back."
}

borrow_off() {
  local d
  if ! d=$(session_borrow_dir); then
    borrow_no_link
    return 1
  fi
  if [ "$d/cfg" -ef "$d/home" ]; then
    echo "session: not borrowing: this session spends from its own login ($(borrow_name "$d/home"))"
    return 0
  fi
  borrow_locked "$d" "$(readlink "$d/home")" || return 1
  echo "session: this session spends from its own login again ($(borrow_name "$d/home"))."
}

borrow_main() {
  if [ $# -eq 1 ]; then
    case "$1" in
      on)  borrow_on; return $? ;;
      off) borrow_off; return $? ;;
    esac
  fi
  echo "usage: session borrow on|off" >&2
  return 2
}
