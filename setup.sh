#!/bin/sh
# setup.sh: put the qmk-ripple commands on PATH. No provisioner required.
#
#   sh setup.sh install     symlink bin/* into ~/.local/bin (idempotent)
#   sh setup.sh check       verify those links ([OK]/[FAIL] + exit code)
#   sh setup.sh uninstall   remove only the links that point into THIS checkout
#   sh setup.sh deps        the system deps (share/deps), one per line
#   sh setup.sh deps install [runtime|test|optional...]
#                           install the missing ones (default runtime)
#                           with sudo apt-get; `install` offers it
#
# Two callers, one contract:
#   - a human, standalone: clone the repo, run `sh setup.sh install`.
#   - a provisioner: tackup's install_pkg_tree() delegates here when this file
#     is executable ("a package that ships its own setup.sh OWNS its layout
#     mapping"), passing PREFIX / XDG_BIN_HOME / XDG_DATA_HOME. Honouring those
#     is why the same script serves both.
#
# A PAYLOAD TREE, NOT A SYMLINK FARM INTO THIS CHECKOUT. User mode copies the
# dirs the commands read into ONE payload and links bin/ into that:
#
#     ~/.local/share/qmk-ripple/{bin,lib,qmk}   COPIES of this repo's tree
#     ~/.local/bin/<cmd>  ->  ~/.local/share/qmk-ripple/bin/<cmd>
#
# WHY IT CHANGED, and it was a live breakage rather than tidiness: this script
# used to symlink ~/.local/bin straight at the checkout, and under a provisioner
# the "checkout" is a pin clone (now ~/.local/src/qmk-ripple; then
# ~/.cache/tackup/pkgs/qmk-ripple), RE-CLONED on every sweep and wiped on
# demand. Every link dangled on the next wipe. Measured here 2026-09-30,
# before the conversion: `check` reported
#
#     [FAIL] ~/.local/bin/qmk-ripple-admin does not point into this checkout
#            (~/.cache/tackup/pkgs/qmk-ripple/bin/... !=
#             ~/src/qmk-ripple/bin/...)
#
# which is that exact split, the deployed clone's links sitting on PATH while
# the checkout's own install thought it owned them. The payload is a copy, so it
# survives the clone being wiped and there is one answer to "what is on PATH".
#
# THE PAYLOAD MUST HOLD EVERY DIR THE COMMANDS READ, not just bin: they
# self-locate by resolving their own real path and reading SIBLINGS, so a link
# into the payload makes `../lib` and `../qmk` the payload's own.
#   lib/  every command imports lib/qmkripple.py (bin/*:  realpath -> ../lib)
#   qmk/  `qmk-ripple-admin build` runs pkg_root()/qmk/build, and
#         firmware_defaults() reads pkg_root()/qmk/ripple_config.h
# Dropping qmk/ would leave `build` broken in a way nothing else notices, since
# it is the one verb a hardware-free test cannot run.
#
# QMKRIPPLE_INSTALL_COPY=1 switches to real-file COPIES under $PREFIX, and also
# installs lib/qmkripple.py, because a symlink farm cannot serve a SYSTEM
# prefix, and because the shared command is published by an INTEGRATOR into a
# root-owned tree rather than by a user into their own. Copy mode is NOT a
# payload: /opt/qmk-ripple IS the payload, one level up. The
# clone lives under a login user's home (0750, and ~/.cache is 0700), so
# /usr/local/bin/qmk-ripple as a symlink is a path another user can see and
# cannot follow. That is not hypothetical: with greeter coverage on, the
# keyboard hook was wired into /etc/vigilance/hooks pointing at ~/bin, the
# greeter could not traverse the home, and the screen blanked while the
# keyboard stayed lit, wired up cleanly, doing nothing.
#
# In copy mode lib/ is copied too, next to bin/ under the same PREFIX, so the
# same self-locating logic (realpath -> ../lib) finds it there.
#
# NON-PRIVILEGED on purpose: this never calls sudo, because the provisioner's
# package mode does not. A system prefix is written by the CALLER running this
# under sudo (which is how tackup does it for vigilance). The one privileged
# step in the package (the raw-HID udev rule) stays behind
# `qmk-ripple-admin install`, reported as a next step rather than run here.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# HOME may be UNSET under a provisioner or a systemd unit, and under `set -u`
# that is an immediate exit on the next line rather than a diagnosable error.
# Derive it from passwd instead of trusting the environment.
if [ -z "${HOME:-}" ]; then
  HOME=$(getent passwd "$(id -u)" | cut -d: -f6)
  [ -n "$HOME" ] || { echo "setup.sh: cannot determine HOME" >&2; exit 1; }
  export HOME
fi
PREFIX=${PREFIX:-$HOME/.local}
BIN=${XDG_BIN_HOME:-$PREFIX/bin}
LIB=${QMKRIPPLE_LIB_DIR:-$PREFIX/lib}
COPY=${QMKRIPPLE_INSTALL_COPY:-0}

PKG=qmk-ripple
# The payload root, user mode only. XDG_DATA_HOME is honoured because a
# provisioner passes it; $PREFIX/share is the fallback so a scratch PREFIX
# stays self-contained.
PAY=${XDG_DATA_HOME:-$PREFIX/share}/$PKG
# Every repo dir that goes into the payload, because a command resolves it as a
# sibling of its own real path. Adding a dir a command reads means adding it
# here, and test/setup.t asserts the set.
PAYLOAD_DIRS="bin lib qmk"

# CLASSIFY PER COMMAND, not per package. Only ONE command here is ever run by
# an identity other than the login user: `qmk-ripple`, which an integrator's
# sleep/wake hook calls as the greeter account so the keyboard darkens before
# anyone has logged in. `qmk-ripple-admin` and `qmk-ripple-bootstrap` are
# human-run (build, flash, audit, one-time setup) and have no business in a
# root-owned tree, so copy mode installs this subset and nothing else.
#
# Which of these is actually PUBLISHED onto PATH is the integrator's call, not
# ours (tackup names them: `share_system_command <prefix> qmk-ripple`). We only
# decide what is ELIGIBLE by putting it in the system tree.
SYSTEM_TOOLS=${QMKRIPPLE_SYSTEM_TOOLS:-qmk-ripple}

# Where an integrator PUBLISHES a shared command. Once qmk-ripple is published
# there, a user-mode install of the SAME name is the banned double: this dir
# precedes ~/.local/bin on PATH, so the system copy silently wins and then rots
# behind the live checkout. We refuse to create that rather than make it and
# describe it.
SHARED_BIN=${SHARED_BIN:-/usr/local/bin}

# published <cmd>: 0 if a shared publish exists that is NOT this checkout's own
# user-mode link (so a plain user install is not mistaken for a publish).
published() {
  _p=$SHARED_BIN/$1
  [ -e "$_p" ] || return 1
  [ "$(readlink -f "$_p")" = "$(readlink -f "$HERE/bin/$1")" ] && return 1
  return 0
}

_first_bin() { each_bin | head -1 | sed 's|.*/||'; }

# _audit_path <file>: nothing on the way to a root-executed file may be
# rewritable by a non-root user.
#
# The FILES being root-owned is not enough, and assuming it was left a real
# hole open: /usr/local sat owned by the login user while /usr/local/bin and
# everything in it was root. A user who owns a directory can rename it and put
# their own in its place, so the greeter would have executed whatever they
# substituted. Every check was green throughout, because each looked at a file
# and never at the path leading to it.
#
# A sticky directory (/tmp) is exempt: its write bit does not let one user
# replace another's entries. A non-root owner is accepted only when it matches
# the file's own owner, which is what makes this pass for an unprivileged
# install into a scratch or home prefix while still catching the mixed case.
# ROOT_NAME is a test seam: in a user namespace root's files read as nobody.
_audit_path() {
  _root=${ROOT_NAME:-root}
  [ -e "$1" ] || return 0
  _owner=$(stat -c '%U' "$1" 2>/dev/null) || return 0
  _p=$(dirname "$1")
  _bad=0
  while :; do
    _po=$(stat -c '%U' "$_p" 2>/dev/null) || break
    _pm=$(stat -c '%A' "$_p" 2>/dev/null) || break
    if [ "$_po" != "$_root" ] && [ "$_po" != "$_owner" ]; then
      echo "[FAIL] $_p is owned by $_po, but $1 is owned by $_owner:"
      echo "       $_po can replace that directory and change what runs"
      _bad=1
    fi
    # WORLD-writable and not sticky: anyone can replace entries here. The
    # GROUP bit is deliberately not checked, because drwxrwxr-x under a private
    # per-user group is the normal shape of a home directory and flagging it
    # would bury the real finding in noise, which is its own failure mode.
    case "$_pm" in
      *t|*T) ;;
      d???????w?)
        echo "[FAIL] $_p is $_pm: world-writable and not sticky"
        _bad=1 ;;
    esac
    [ "$_p" = "/" ] && break
    _p=$(dirname "$_p")
  done
  [ "$_bad" = 0 ]
}

# Exit 2, the usage exit: a provisioner asking a verb this script lacks reads
# 2 as "not adopted" and anything else as a broken package (shared-notes
# _install-placement.md).
usage() {
  echo "usage: sh setup.sh {install | check | uninstall | deps}" >&2
  exit 2
}

# --- deps: share/deps, probed through lib/deps_lib ------------------------
# lib/deps_lib is the shared-notes canonical, vendored; the list is the only
# copy of the names. deps_report renders it: a missing runtime dep FAILs
# naming its package, a missing test dep WARNs, optional ones are counted.
. "$HERE/lib/deps_lib"
# QMK_RIPPLE_DEPS_LIST is a TEST seam (test/deps.t feeds a list it can fail).
DEPS_LIST=${QMK_RIPPLE_DEPS_LIST:-$HERE/share/deps}
_check_deps() { deps_report "$DEPS_LIST" '' "$0"; }

# Every command the package ships, discovered rather than listed, so adding one
# to bin/ needs no edit here (and cannot be silently forgotten).
each_bin() {
  if [ "$COPY" = 1 ]; then
    # System tree: the shared subset only (see SYSTEM_TOOLS).
    for _b in $SYSTEM_TOOLS; do
      [ -x "$HERE/bin/$_b" ] || { echo "setup.sh: no bin/$_b" >&2; exit 1; }
      printf '%s\n' "$HERE/bin/$_b"
    done
  else
    for _b in "$HERE"/bin/*; do
      [ -f "$_b" ] && [ -x "$_b" ] && printf '%s\n' "$_b"
    done
  fi
}

# _place <src> <dst>: install one file, copy-or-link per mode.
#
# --remove-destination: replacing a file another process is running can fail
# ETXTBSY otherwise; unlinking first lets a live process keep the old inode.
#
# THE CHOWN IS NOT OPTIONAL, and is why this is a function rather than a bare
# cp. Vigilance hit it on a real box: a root install that preserves the
# source's ownership leaves a system binary owned by the LOGIN USER, a file
# the greeter executes that an unprivileged account can rewrite at will. Plain
# cp does not preserve ownership the way `cp -a` does, but being explicit costs
# nothing and the failure is privilege escalation, so assert it rather than
# rely on a flag's default.
_place() {
  if [ "$COPY" = 1 ]; then
    cp -f --remove-destination "$1" "$2"
    chmod "$3" "$2"
    if [ "$(id -u)" = 0 ]; then chown root:root "$2"; fi
  else
    ln -rsfn "$1" "$2"
  fi
}

# _payload_guard: refuse to let anything but a plausible payload path reach a
# delete. The standing rule is that `rm -rf` never runs on an unexpanded
# variable; this is the expanded-and-CHECKED half of it, and the reason it is
# not paranoia is that mux's own harness deleted mux's working tree when an
# empty value reached `rm -rf` at trap fire time.
_payload_guard() {
  case $PAY in
    /*/*/*) ;;
    *) echo "setup.sh: refusing to touch a payload at '$PAY'" >&2; return 1 ;;
  esac
  case $PAY in
    */$PKG) ;;
    *) echo "setup.sh: payload '$PAY' does not end in /$PKG" >&2; return 1 ;;
  esac
}

# _payload_stage: build the new payload BESIDE the live one and swap it in, so
# a run that dies halfway leaves the working install alone rather than a
# half-copied tree on PATH.
#
# cp -R into a FRESH directory, never over the live one, which also sidesteps
# the trap in the other direction: a plain `cp` onto a path that is currently a
# SYMLINK writes THROUGH it, and before this conversion every one of these
# paths was a symlink into the checkout.
_payload_stage() {
  _payload_guard || return 1
  _new=$PAY.new
  _old=$PAY.old
  rm -rf -- "$_new" "$_old"
  mkdir -p "$_new"
  for _d in $PAYLOAD_DIRS; do
    if [ ! -d "$HERE/$_d" ]; then
      echo "setup.sh: no $_d/ to stage; the checkout is incomplete" >&2
      rm -rf -- "$_new"
      return 1
    fi
    cp -R "$HERE/$_d" "$_new/" || { rm -rf -- "$_new"; return 1; }
  done
  # Prove the thing we are about to put on PATH before putting it there.
  if [ ! -x "$_new/bin/$PKG" ] || [ ! -f "$_new/lib/qmkripple.py" ]; then
    echo "setup.sh: staged payload is missing bin/$PKG or lib/qmkripple.py" >&2
    rm -rf -- "$_new"
    return 1
  fi
  if [ -d "$PAY" ]; then mv -- "$PAY" "$_old"; fi
  mv -- "$_new" "$PAY"
  rm -rf -- "$_old"
}

do_install() {
  # Deps first, before anything is placed: on a terminal the missing ones
  # are installed (sudo asks); off one the command is named and this fails.
  deps_ensure "$DEPS_LIST" "$0" || return 1
  mkdir -p "$BIN"
  if [ "$COPY" = 1 ]; then _verb=copied; else _verb=linked; fi
  # USER MODE: stage the payload FIRST, so the links below have something real
  # to point at and never briefly point at a tree being written.
  if [ "$COPY" != 1 ]; then
    _payload_stage || return 1
    echo "payload $PAY ($PAYLOAD_DIRS)"
  fi
  _n=0
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    _c=$(basename "$b")
    if [ "$COPY" != 1 ] && published "$_c"; then
      echo "SKIP $BIN/$_c: already published at $SHARED_BIN/$_c"
      echo "     (installing it here too would put $_c on PATH TWICE, and"
      echo "      $SHARED_BIN wins; the shared copy is the only one)"
      continue
    fi
    if [ "$COPY" = 1 ]; then
      _place "$b" "$BIN/$_c" 0755
    else
      # Point INTO THE PAYLOAD, not at $b. $b is this checkout, which under a
      # provisioner is the clone that gets wiped.
      ln -sfn "$PAY/bin/$_c" "$BIN/$_c"
    fi
    echo "$_verb $BIN/$_c"
    _n=$((_n + 1))
  done <<EOF
$(each_bin)
EOF
  if [ "$COPY" = 1 ]; then
    # lib travels with the tree: the commands resolve it beside their OWN real
    # path, so under a system prefix it has to be there, not in the checkout.
    mkdir -p "$LIB"
    _place "$HERE/lib/qmkripple.py" "$LIB/qmkripple.py" 0644
    echo "$_verb $LIB/qmkripple.py"
  fi
  echo "qmk-ripple: $_n command(s) installed into $BIN"
  case ":$PATH:" in
    *":$BIN:"*) ;;
    *) echo ""
       echo "NOTE: $BIN is not on your PATH. Add it, or the commands will"
       echo "      not be found. A caller with a minimal environment (a"
       echo "      compositor lock hook, say) needs it too." ;;
  esac
  echo ""
  echo "Next: the raw-HID udev rule, the one privileged step (not done here):"
  echo "    qmk-ripple-admin install"
  echo "On a keyboard that has never run this firmware, start with:"
  echo "    qmk-ripple-bootstrap"
}

do_check() {
  _rc=0
  _n=0
  # The commands import lib/qmkripple.py by resolving their own path. If that
  # is missing they still EXIST and `command -v` still finds them; they just
  # fail at startup. A caller like panel-power runs them with output discarded
  # and the exit code ignored (deliberately: a dimming hiccup must never wedge
  # a lock screen), so that failure is INVISIBLE downstream and shows up only
  # as a keyboard that quietly stopped blanking. Hence: check it here.
  if [ ! -f "$HERE/lib/qmkripple.py" ]; then
    echo "[FAIL] lib/qmkripple.py missing: every command will fail to start"
    _rc=1
  elif [ "$COPY" = 1 ] && [ ! -f "$LIB/qmkripple.py" ]; then
    # In copy mode the commands resolve lib next to the PREFIX, not in the
    # checkout, so the copy is what has to be there.
    echo "[FAIL] $LIB/qmkripple.py missing: copied commands cannot start"
    _rc=1
  elif [ "$COPY" = 1 ] && ! cmp -s "$LIB/qmkripple.py" "$HERE/lib/qmkripple.py"
  then
    echo "[FAIL] $LIB/qmkripple.py is a STALE copy"
    _rc=1
  elif [ "$COPY" != 1 ] && [ -d "$PAY" ] && \
       ! cmp -s "$PAY/lib/qmkripple.py" "$HERE/lib/qmkripple.py"; then
    # User mode: the PAYLOAD's copy is the one that runs. The checkout's being
    # fine says nothing, which is the whole point of copying it.
    echo "[FAIL] $PAY/lib/qmkripple.py is missing or STALE (re-run install)"
    _rc=1
  else
    echo "[OK]   lib/qmkripple.py present"
  fi
  # USER MODE: the payload is what the links point at, so it is the thing that
  # has to exist. Checked BEFORE the per-command loop, because every finding
  # below is a consequence of this one and reporting ten of them hides it.
  if [ "$COPY" != 1 ]; then
    if [ ! -d "$PAY" ] || [ -L "$PAY" ]; then
      echo "[FAIL] no payload at $PAY (expected a real directory)"
      _rc=1
    else
      _miss=
      for _d in $PAYLOAD_DIRS; do
        if [ ! -d "$PAY/$_d" ]; then _miss="$_miss $_d"; fi
      done
      if [ -n "$_miss" ]; then
        echo "[FAIL] payload $PAY is missing:$_miss"
        echo "       the commands resolve these as siblings of their own path,"
        echo "       so a missing one breaks at runtime, not at install"
        _rc=1
      else
        echo "[OK]   payload $PAY ($PAYLOAD_DIRS)"
      fi
    fi
  fi
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    _n=$((_n + 1))
    _c0=$(basename "$b")
    _l=$BIN/$_c0
    if [ "$COPY" != 1 ] && published "$_c0"; then
      # Published as shared. Absent from ~/.local/bin is CORRECT here; present
      # is the double the standard bans, and it is invisible to a plain
      # `command -v` (one winner reads as no shadow).
      if [ -e "$_l" ] || [ -L "$_l" ]; then
        echo "[FAIL] $(basename "$b") is on PATH TWICE: $_l shadowed by"
        echo "       $SHARED_BIN/$(basename "$b"): remove the user copy"
        _rc=1
      else
        echo "[OK]   $(basename "$b") published at $SHARED_BIN (not here)"
      fi
      continue
    fi
    if [ ! -e "$_l" ]; then
      echo "[FAIL] missing $_l"
      _rc=1
    elif [ "$COPY" = 1 ]; then
      # Copy mode: a symlink here is the bug tackup documents (a path the
      # greeter can see and cannot follow into a 0750 home), and a copy that
      # has drifted from the checkout is the other one. Both are caught.
      if [ -L "$_l" ]; then
        echo "[FAIL] $_l is a SYMLINK; copy mode needs a real file"
        _rc=1
      elif ! cmp -s "$_l" "$b"; then
        echo "[FAIL] $_l is a STALE copy (differs from the checkout)"
        _rc=1
      else
        echo "[OK]   $_l (copy)"
      fi
    elif [ "$(readlink -f "$_l")" != "$(readlink -f "$PAY/bin/$_c0")" ]; then
      # It must resolve INTO THE PAYLOAD. Pointing at the checkout is the old
      # model and is now a finding in its own right: under a provisioner the
      # checkout is a clone that gets wiped, and the link dangles.
      echo "[FAIL] $_l does not resolve into the payload"
      echo "       ($(readlink -f "$_l") != $PAY/bin/$_c0)"
      _rc=1
    elif ! "$_l" --help >/dev/null 2>&1; then
      # Present and correctly linked, but does not RUN. Catches a broken
      # layout, a bad interpreter, a syntax error, all of which a caller
      # that ignores exit codes would swallow.
      echo "[FAIL] $_l is linked but does not run (try: $_l --help)"
      _rc=1
    else
      echo "[OK]   $_l"
    fi
  done <<EOF
$(each_bin)
EOF
  [ "$_n" -gt 0 ] || { echo "[FAIL] no executables in $HERE/bin"; _rc=1; }
  # NOTHING ON PATH MAY RESOLVE INTO A PACKAGE CLONE. This is the invariant the
  # payload conversion exists to establish, so it is asserted directly rather
  # than inferred from the link checks above: a provisioner RE-CLONES its
  # package clones on every sweep and wipes them on demand, so a link
  # resolving in there works right up until it silently does not. The clone
  # bases, every one a provisioner has used: drydock's ~/.local/src/<pkg>
  # and /usr/local/src/<pkg> (contract 52), its root mode's
  # /var/cache/<prog>/pkgs, and the retired ~/.cache/<prog>/pkgs. A base
  # missing here makes this check pass without looking.
  #
  # Deliberately matched on the PATH SHAPE and not on $HERE. Running this script
  # FROM the clone is the normal provisioner case and is fine, because the
  # payload is a copy; what must never happen is an installed path resolving
  # back into one.
  _clone_bad=0
  for _p in "$PAY" $(each_bin | sed "s|^$HERE/bin/|$BIN/|"); do
    [ -e "$_p" ] || continue
    case "$(readlink -f "$_p")" in
      */.local/src/*|*/usr/local/src/*|*/var/cache/*/pkgs/*|*/.cache/*/pkgs/*)
        echo "[FAIL] $_p resolves into a package clone:"
        echo "       $(readlink -f "$_p")"
        echo "       that clone is re-cloned every sweep, so this will dangle"
        _clone_bad=1; _rc=1 ;;
    esac
  done
  if [ "$_clone_bad" = 0 ]; then
    echo "[OK]   nothing installed resolves into a package clone"
  fi
  # AUDIT THE PATH THE CALLER ACTUALLY RESOLVES, not just the one the files
  # sit on. These were the only two audited, and both walk the $PREFIX tree,
  # so the check could not see the very case it was written for: /usr/local
  # owned by the login user with /usr/local/bin and everything under it root.
  # The greeter reaches this command as $SHARED_BIN/<cmd>, so whoever can
  # replace a directory on THAT path chooses what the greeter executes, no
  # matter how the /opt tree is owned. Measured 2026-09-29: the /opt side was
  # clean and green while /usr/local was still jello-owned.
  if [ "$COPY" = 1 ]; then
    _audit_path "$BIN/$(_first_bin)" || _rc=1
    _audit_path "$LIB/qmkripple.py" || _rc=1
    for _pub in $SYSTEM_TOOLS; do
      [ -e "$SHARED_BIN/$_pub" ] || continue
      _audit_path "$SHARED_BIN/$_pub" || _rc=1
    done
  fi
  # In copy mode the tree is DELIBERATELY off PATH: only the integrator's
  # single /usr/local/bin symlink is published, so warning that $BIN is absent
  # from PATH would be advice to create the very double the standard bans.
  # Invert it: the system tree being ON PATH is the thing worth flagging.
  case ":$PATH:" in
    *":$BIN:"*)
      if [ "$COPY" = 1 ]; then
        echo "[WARN] $BIN is ON PATH; the system tree should not be."
        echo "       Publish one symlink instead, or the command resolves twice"
      else
        echo "[OK]   $BIN is on PATH"
      fi ;;
    *)
      if [ "$COPY" = 1 ]; then
        echo "[OK]   $BIN correctly off PATH (published via a symlink)"
      else
        echo "[WARN] $BIN is not on PATH in this shell"
      fi ;;
  esac
  _check_deps || _rc=1
  return "$_rc"
}

do_uninstall() {
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    _c0=$(basename "$b")
    _l=$BIN/$_c0
    # Only remove a link we own. A same-named command from somewhere else is
    # left alone rather than silently deleted. "Ours" now means it resolves
    # into the payload; the checkout arm stays so an install predating the
    # payload conversion is still cleaned up rather than orphaned on PATH.
    if [ -L "$_l" ] && \
       { [ "$(readlink -f "$_l")" = "$(readlink -f "$PAY/bin/$_c0")" ] || \
         [ "$(readlink -f "$_l")" = "$(readlink -f "$b")" ]; }; then
      rm -f "$_l"
      echo "removed $_l"
    elif [ "$COPY" = 1 ] && [ -f "$_l" ] && cmp -s "$_l" "$b"; then
      rm -f "$_l"
      echo "removed $_l (copy)"
    elif [ -e "$_l" ]; then
      echo "left alone (not ours): $_l"
    fi
  done <<EOF
$(each_bin)
EOF
  # The payload last, and only in user mode: copy mode's $PREFIX IS the tree an
  # integrator owns, so removing it is their call, not ours.
  if [ "$COPY" != 1 ] && [ -e "$PAY" ]; then
    if _payload_guard; then
      rm -rf -- "$PAY"
      echo "removed $PAY"
    fi
  fi
  echo ""
  echo "The udev rule is NOT removed by this; it is root-owned:"
  echo "    sudo rm -f /etc/udev/rules.d/60-qmk-ripple.rules"
}

# _deps_verb deps [install [scope...]]: the list, or installing from it
# (deps_install: what is missing, that root is needed, then sudo apt-get).
# Any other argument is refused with 1: 2 would read as "not adopted".
_deps_verb() {
  [ "$#" -gt 1 ] || { deps_lines < "$DEPS_LIST"; return; }
  [ "$2" = install ] || {
    echo "setup.sh: deps takes only 'install' ('$2'): one list" >&2; exit 1; }
  shift 2
  for _ds; do
    case $_ds in runtime|test|optional) ;;
      *) echo "setup.sh: deps install: no scope '$_ds'" >&2; exit 1 ;; esac
  done
  deps_install "$DEPS_LIST" "$@"
}

case "${1:-}" in
  install)   do_install ;;
  check)     do_check ;;
  uninstall) do_uninstall ;;
  deps)      _deps_verb "$@" ;;
  *)         usage ;;
esac
