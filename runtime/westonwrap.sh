#!/bin/sh
# SPDX-License-Identifier: MIT
# PortMaster-compatible Weston + XWayland wrapper for Gizlet OS (io.gizlet.runtime-westonpack).
#
# Supported CLI contracts:
#   1. PortMaster Westonpack v0.2/v0.3 standard form:
#        westonwrap.sh <backend> <renderer> <shell> <gl_library> [ENV=VAL ...] [cmd [args...]]
#      Short backend form:
#        westonwrap.sh <backend> [ENV=VAL ...] [cmd [args...]]
#   2. Positional weston_dir / weston_bin form:
#        westonwrap.sh <weston_dir> <weston_bin> [backend [renderer shell gl_lib]] [ENV=VAL ...] [cmd [args...]]
#   3. Cleanup:
#        westonwrap.sh cleanup
#   4. Direct command (auto backend: DRM with headless fallback):
#        westonwrap.sh -- [ENV=VAL ...] <cmd> [args...]
#
# Non-root / gizlet/os#180 compatibility:
#   - Works under unprivileged UIDs (20000+) with NoNewPrivileges and no /etc/passwd entry.
#   - Places XDG_RUNTIME_DIR in writable $XDG_RUNTIME_DIR, $GIZLET_SAVE_DIR, or /tmp (mode 0700).
#   - Uses Runtime 1 loader ($GIZLET_RUNTIME_1/lib/ld-linux-aarch64.so.1) and Runtime 1 Mesa 26.2
#     Panfrost / EGL / GLES / GBM / DRM libraries.
#   - Configures LIBSEAT_BACKEND without requiring root (seatd socket -> builtin+SEATD_VTBOUND=0 -> noop).
#   - Traps EXIT/INT/TERM/HUP to tear down Weston, Xwayland, and all child processes cleanly.
set -eu

usage() {
    cat <<'EOF'
Usage:
  westonwrap.sh <backend> <renderer> <shell> <gl_library> [ENV=VAL ...] [cmd [args...]]
  westonwrap.sh <backend> [ENV=VAL ...] [cmd [args...]]
  westonwrap.sh <weston_dir> <weston_bin> [ENV=VAL ...] <cmd> [args...]
  westonwrap.sh cleanup
  westonwrap.sh -- [ENV=VAL ...] <cmd> [args...]

Backends:   drm, headless, auto, wayland
Renderers:  auto, gl, pixman, noop, vulkan
Shells:     kiosk, desktop
GL modes:   system, panfrost, auto, llvmpipe, virgl, zink, gl4es,
            crusty_x11egl, crusty_glx_gl4es, crusty_gbm, crusty_virgl
EOF
}

sh_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

resolve_weston_dir() {
    _d=$(CDPATH='' cd -- "$(dirname -- "$1")" && pwd -P)
    if [ -d "$_d/usr/lib/aarch64-linux-gnu/libweston-16" ]; then
        printf '%s\n' "$_d"
    elif [ -d "$_d/../usr/lib/aarch64-linux-gnu/libweston-16" ]; then
        CDPATH='' cd -- "$_d/.." && pwd -P
    elif [ -d "$_d/../../usr/lib/aarch64-linux-gnu/libweston-16" ]; then
        CDPATH='' cd -- "$_d/../.." && pwd -P
    else
        printf '%s\n' "$_d"
    fi
}

is_backend() {
    case "${1:-}" in
        drm|headless|auto|wayland) return 0 ;;
        *) return 1 ;;
    esac
}

is_renderer() {
    case "${1:-}" in
        auto|gl|pixman|noop|vulkan) return 0 ;;
        *) return 1 ;;
    esac
}

is_shell() {
    case "${1:-}" in
        kiosk|desktop|kiosk-shell.so|desktop-shell.so) return 0 ;;
        *) return 1 ;;
    esac
}

is_gl_lib() {
    case "${1:-}" in
        system|panfrost|auto|llvmpipe|virgl|zink|gl4es|crusty_*) return 0 ;;
        *) return 1 ;;
    esac
}

is_env_assign() {
    case "${1:-}" in
        *=*)
            _k=${1%%=*}
            case "$_k" in
                ""|[0-9]*|*[!A-Za-z0-9_]*) return 1 ;;
                *) return 0 ;;
            esac
            ;;
        *) return 1 ;;
    esac
}

resolve_weston_bin() {
    _dir=$1
    _cand=$2
    for _p in "$_cand" "$_dir/$_cand" "$_dir/usr/bin/$_cand" "$_dir/bin/$_cand"; do
        if [ -f "$_p" ] && [ -x "$_p" ]; then
            printf '%s\n' "$_p"
            return 0
        fi
    done
    return 1
}

ensure_private_dir() {
    _dir=$1
    if [ -L "$_dir" ]; then
        return 1
    fi
    if [ ! -e "$_dir" ]; then
        mkdir -m 0700 -p "$_dir" 2>/dev/null || return 1
    fi
    [ ! -L "$_dir" ] && [ -d "$_dir" ] && chmod 0700 "$_dir" 2>/dev/null && [ -w "$_dir" ]
}

init_runtime_dirs() {
    UID_NUM=$(id -u)
    XDG_DIR=""

    if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ "${#XDG_RUNTIME_DIR}" -le 76 ]; then
        if ensure_private_dir "$XDG_RUNTIME_DIR"; then
            XDG_DIR=$XDG_RUNTIME_DIR
        fi
    fi

    if [ -z "$XDG_DIR" ] && [ -n "${GIZLET_SAVE_DIR:-}" ] && [ -d "$GIZLET_SAVE_DIR" ] && [ ! -L "$GIZLET_SAVE_DIR" ] && [ -w "$GIZLET_SAVE_DIR" ]; then
        _cand="$GIZLET_SAVE_DIR/.weston-run"
        if [ "${#_cand}" -le 76 ] && ensure_private_dir "$_cand"; then
            XDG_DIR=$_cand
        fi
    fi

    if [ -z "$XDG_DIR" ]; then
        _base="${TMPDIR:-/tmp}"
        _cand="$_base/weston-run-$UID_NUM"
        if ensure_private_dir "$_cand"; then
            XDG_DIR=$_cand
        else
            XDG_DIR=$(mktemp -d "$_base/weston-run-${UID_NUM}.XXXXXX")
            chmod 0700 "$XDG_DIR"
        fi
    fi

    export XDG_RUNTIME_DIR="$XDG_DIR"
    STATE_DIR="${WESTONWRAP_STATE_DIR:-$XDG_RUNTIME_DIR/westonwrap}"
    ensure_private_dir "$STATE_DIR"
}

list_descendants() {
    _parent=$1
    _children=""
    if [ -d "/proc/$_parent/task" ]; then
        for _cf in "/proc/$_parent/task/"*/children; do
            [ -r "$_cf" ] || continue
            while IFS= read -r _line || [ -n "$_line" ]; do
                for _cpid in $_line; do
                    [ -n "$_cpid" ] && _children="$_children $_cpid"
                done
            done < "$_cf"
        done
    fi
    if [ -z "$_children" ]; then
        for _st in /proc/[0-9]*/stat; do
            [ -r "$_st" ] || continue
            _p=${_st#/proc/}
            _p=${_p%/stat}
            [ "$_p" = "$_parent" ] && continue
            _stat_line=$(cat "$_st" 2>/dev/null) || continue
            _after_comm=${_stat_line##*) }
            # shellcheck disable=SC2086
            set -- $_after_comm
            if [ "${2:-}" = "$_parent" ]; then
                _children="$_children $_p"
            fi
        done
    fi
    for _c in $_children; do
        printf '%s\n' "$_c"
        list_descendants "$_c"
    done
}

is_alive_non_zombie() {
    _p=$1
    kill -0 "$_p" 2>/dev/null || return 1
    if [ -r "/proc/$_p/stat" ]; then
        _st=$(cat "/proc/$_p/stat" 2>/dev/null) || return 1
        _after=${_st##*) }
        case "$_after" in
            Z*|X*|x*) return 1 ;;
        esac
    fi
    return 0
}

add_unique_pid() {
    _list=$1
    _cand=$2
    case "$_cand" in
        ""|*[!0-9]*) printf '%s' "$_list"; return 0 ;;
    esac
    case " $_list " in
        *" $_cand "*) printf '%s' "$_list" ;;
        *) printf '%s' "${_list:+$_list }$_cand" ;;
    esac
}

collect_tree_into() {
    _acc=$1
    shift
    for _seed in "$@"; do
        _acc=$(add_unique_pid "$_acc" "$_seed")
        for _d in $(list_descendants "$_seed" 2>/dev/null || true); do
            _acc=$(add_unique_pid "$_acc" "$_d")
        done
    done
    printf '%s' "$_acc"
}

terminate_pid_tree() {
    _root=$1
    _pgid=${2:-}
    [ -n "$_root" ] || return 0
    case "$_root" in
        *[!0-9]*) return 0 ;;
    esac

    # Snapshot the entire descendant tree BEFORE signaling so children that
    # ignore SIGTERM and get reparented when their parent exits stay tracked
    # through SIGKILL escalation.
    _tracked=$(collect_tree_into "" "$_root")

    if [ -n "$_pgid" ]; then
        kill -TERM -"$_pgid" 2>/dev/null || true
    fi
    for _p in $_tracked; do
        kill -TERM "$_p" 2>/dev/null || true
    done

    _i=0
    while [ "$_i" -lt 40 ]; do
        _alive=0
        # Also sweep any newly forked descendants of still-live tracked PIDs.
        _live=""
        for _p in $_tracked; do
            if is_alive_non_zombie "$_p"; then
                _alive=1
                _live="${_live:+$_live }$_p"
            fi
        done
        if [ -n "$_live" ]; then
            # shellcheck disable=SC2086
            _tracked=$(collect_tree_into "$_tracked" $_live)
        fi
        if [ "$_alive" -eq 0 ] && [ -n "$_pgid" ] && kill -0 -"$_pgid" 2>/dev/null; then
            _alive=1
        fi
        [ "$_alive" -eq 0 ] && break
        sleep 0.05
        _i=$((_i + 1))
    done

    # Escalate to SIGKILL for the dedicated process group and every tracked PID
    # (including any reparented descendants that ignored SIGTERM).
    if [ -n "$_pgid" ]; then
        kill -KILL -"$_pgid" 2>/dev/null || true
    fi
    for _p in $_tracked; do
        if is_alive_non_zombie "$_p"; then
            _tracked=$(collect_tree_into "$_tracked" "$_p")
        fi
    done
    for _p in $_tracked; do
        kill -KILL "$_p" 2>/dev/null || true
    done

    _j=0
    while [ "$_j" -lt 20 ]; do
        _still=0
        for _p in $_tracked; do
            if is_alive_non_zombie "$_p"; then
                _still=1
                break
            fi
        done
        if [ "$_still" -eq 0 ] && [ -n "$_pgid" ] && kill -0 -"$_pgid" 2>/dev/null; then
            _still=1
        fi
        [ "$_still" -eq 0 ] && break
        sleep 0.05
        _j=$((_j + 1))
    done
    wait "$_root" 2>/dev/null || true
}

is_weston_pid() {
    _pid=$1
    [ -r "/proc/$_pid/cmdline" ] || return 1
    tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null | grep -q 'weston'
}

cleanup_state_dir() {
    _sdir=$1
    [ -d "$_sdir" ] || return 0

    for _pf in "$_sdir"/session-*/weston.pid "$_sdir"/active.pid; do
        [ -f "$_pf" ] || continue
        _pid=$(cat "$_pf" 2>/dev/null || true)
        _pgid=""
        _pg_file="${_pf%.pid}.pgid"
        if [ -f "$_pg_file" ]; then
            _pgid=$(cat "$_pg_file" 2>/dev/null || true)
        fi
        if [ -n "$_pid" ] && is_weston_pid "$_pid"; then
            terminate_pid_tree "$_pid" "$_pgid"
        fi
        rm -f "$_pf" "$_pg_file"
    done

    for _sess in "$_sdir"/session-*; do
        [ -d "$_sess" ] || continue
        if [ -f "$_sess/socket.name" ]; then
            _sock=$(cat "$_sess/socket.name" 2>/dev/null || true)
            if [ -n "$_sock" ]; then
                rm -f "$XDG_RUNTIME_DIR/$_sock" "$XDG_RUNTIME_DIR/$_sock.lock"
            fi
        fi
        rm -rf "$_sess"
    done

    rm -f "$_sdir/active.env" "$_sdir/active.pid"
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    usage
    exit 0
fi

if [ "${1:-}" = "cleanup" ]; then
    init_runtime_dirs
    cleanup_state_dir "$STATE_DIR"
    exit 0
fi

WESTON_DIR=$(resolve_weston_dir "$0")
WESTON_BIN=""
BACKEND="${WESTON_BACKEND:-auto}"
RENDERER="${WESTON_RENDERER:-auto}"
SHELL_NAME="${WESTON_SHELL:-kiosk}"
GL_LIB="${WESTON_GL_LIB:-system}"

if [ $# -ge 2 ] && [ -d "$1" ]; then
    if _resolved_bin=$(resolve_weston_bin "$1" "$2"); then
        WESTON_DIR=$(CDPATH='' cd -- "$1" && pwd -P)
        WESTON_BIN=$_resolved_bin
        shift 2
    fi
fi

if [ $# -ge 1 ]; then
    if [ "$1" = "--" ]; then
        shift
    elif is_backend "$1"; then
        BACKEND=$1
        shift
        if [ $# -ge 3 ] && is_renderer "$1" && is_shell "$2" && is_gl_lib "$3"; then
            RENDERER=$1
            SHELL_NAME=$2
            GL_LIB=$3
            shift 3
        elif [ $# -eq 2 ] && is_renderer "$1" && is_shell "$2"; then
            RENDERER=$1
            SHELL_NAME=$2
            shift 2
        elif [ $# -eq 1 ] && is_renderer "$1"; then
            RENDERER=$1
            shift
        fi
    fi
fi

# Only a test-only, pinned package replaces these literals at assembly time.
G31_GENERATION=''
G31_RUNTIME=''
G31_WESTON=''
RT1="${GIZLET_RUNTIME_1:-/data/device/runtime/1}"
WESTON_LIB="$WESTON_DIR/usr/lib/aarch64-linux-gnu"
if [ -n "$G31_GENERATION" ]; then
    # No session, display lock or child process before the pair is verified.
    if [ "${G31_DIAGNOSTIC:-0}" != 1 ] && [ -n "${LD_PRELOAD:-}${WRAPPED_PRELOAD:-}" ]; then
        echo 'westonwrap.sh: inherited preload requires G31_DIAGNOSTIC=1' >&2
        exit 1
    fi
    case "$RT1" in /*) ;; *) echo 'G31 requires an absolute Runtime 1 root' >&2; exit 1 ;; esac
    case "$RT1$WESTON_DIR" in *:*) echo 'G31 roots cannot contain a colon' >&2; exit 1 ;; esac
    verify_layer() (
        cd "$1" || exit 1
        printf '%s' "$2" | while read -r _digest _file; do
            [ -f "$_file" ] && [ ! -L "$_file" ] || exit 1
        done || exit 1
        printf '%s' "$2" | sha256sum -c - >/dev/null
    )
    if ! verify_layer "$RT1" "$G31_RUNTIME" ||
       ! verify_layer "$WESTON_DIR" "$G31_WESTON" ||
       [ -e "$RT1/lib/libGLX_mesa.so.0" ] || [ -e "$WESTON_LIB/libGLX_mesa.so.0" ] ||
       [ -e "$WESTON_LIB/libg31_core.so.1" ] || [ -e "$RT1/lib/libGLX_g31.so.0" ]; then
        echo "westonwrap.sh: incomplete or mixed G31 generation $G31_GENERATION" >&2
        exit 1
    fi
    if [ "${G31_DIAGNOSTIC:-0}" = 1 ]; then
        echo 'westonwrap.sh: G31 diagnostic overrides enabled, exclude this session from qualification' >&2
    else
        case "$GL_LIB" in
            system|auto|panfrost|crusty_x11egl|crusty_gbm) ;;
            *) echo "westonwrap.sh: $GL_LIB requires G31_DIAGNOSTIC=1" >&2; exit 1 ;;
        esac
        unset LIBGL_ALWAYS_SOFTWARE GALLIUM_DRIVER MESA_LOADER_DRIVER_OVERRIDE MESA_SHADER_CACHE_DIR
        unset __GLX_FORCE_VENDOR_LIBRARY_0 __GLX_FORCE_VENDOR_LIBRARY_1
        unset LIBGL_ALWAYS_INDIRECT MESA_VK_DEVICE_SELECT VK_LOADER_DRIVERS_SELECT VK_LOADER_DRIVERS_DISABLE
        unset MESA_GL_VERSION_OVERRIDE MESA_GLES_VERSION_OVERRIDE MESA_GLSL_VERSION_OVERRIDE
        unset PAN_I_WANT_A_BROKEN_VULKAN_DRIVER VK_ICD_FILENAMES VK_ADD_DRIVER_FILES
        unset __GLX_VENDOR_LIBRARY_NAME __EGL_VENDOR_LIBRARY_DIRS __EGL_VENDOR_LIBRARY_FILENAMES
        unset LIBGL_DRIVERS_PATH GBM_BACKENDS_PATH DRIRC_CONFIGDIR VK_DRIVER_FILES LIBGL_ES LIBGL_FB
        for _arg in "$@"; do
            is_env_assign "$_arg" || break
            case "$_arg" in
                LD_PRELOAD=?*|WRAPPED_PRELOAD=?*) echo 'westonwrap.sh: preload requires G31_DIAGNOSTIC=1' >&2; exit 1 ;;
            esac
            case "${_arg%%=*}" in
                __EGL_*|__GLX_*|VK_*|LIBGL_*|MESA_*|GALLIUM_DRIVER|GBM_BACKENDS_PATH|GIZLET_RUNTIME_1|LD_LIBRARY_PATH)
                    echo "westonwrap.sh: ${_arg%%=*} requires G31_DIAGNOSTIC=1" >&2
                    exit 1 ;;
            esac
        done
    fi
    if [ -z "${__EGL_VENDOR_LIBRARY_DIRS:-}" ]; then
        export __EGL_VENDOR_LIBRARY_FILENAMES="${__EGL_VENDOR_LIBRARY_FILENAMES:-$RT1/share/glvnd/egl_vendor.d/50_g31.json}"
        export __EGL_VENDOR_LIBRARY_DIRS="$RT1/share/glvnd/egl_vendor.d"
    fi
    export VK_DRIVER_FILES="${VK_DRIVER_FILES:-${VK_ICD_FILENAMES:-$RT1/share/vulkan/icd.d/g31_icd.json}}"
    if [ "${1:-}" = --check-g31 ]; then
        printf '%s\n' "$G31_GENERATION" "${__EGL_VENDOR_LIBRARY_FILENAMES:-$__EGL_VENDOR_LIBRARY_DIRS}" "$VK_DRIVER_FILES" \
            "${__GLX_VENDOR_LIBRARY_NAME-unset}" "${GALLIUM_DRIVER-unset}" "${LIBGL_ALWAYS_SOFTWARE-unset}"
        exit 0
    fi
    if [ ! -x "$RT1/lib/ld-linux-aarch64.so.1" ]; then
        echo "westonwrap.sh: missing Runtime 1 loader" >&2
        exit 1
    fi
elif [ -e "$RT1/share/doc/g31/graphics.json" ] || [ -e "$WESTON_LIB/libGLX_g31.so.0" ]; then
    echo 'westonwrap.sh: Mesa Westonpack cannot use a G31 development generation' >&2
    exit 1
fi

if [ -z "$WESTON_BIN" ]; then
    WESTON_BIN=$(resolve_weston_bin "$WESTON_DIR" "usr/bin/weston") || {
        echo "westonwrap.sh: cannot locate weston binary under $WESTON_DIR" >&2
        exit 127
    }
fi

# Determine whether a wrapped command was provided (vs detached startup).
HAS_CMD=0
for _arg in "$@"; do
    if [ "$_arg" = "--" ] || ! is_env_assign "$_arg"; then
        HAS_CMD=1
        break
    fi
done

init_runtime_dirs

WESTON_PLUGINS="$WESTON_LIB/weston"
LIBWESTON_PLUGINS="$WESTON_LIB/libweston-16"

if [ -d "$RT1/lib" ]; then
    WESTON_LD_PATH="$RT1/lib:$WESTON_PLUGINS:$LIBWESTON_PLUGINS:$WESTON_LIB"
else
    WESTON_LD_PATH="$WESTON_PLUGINS:$LIBWESTON_PLUGINS:$WESTON_LIB"
fi

RT1_LOADER=""
if [ -x "$RT1/lib/ld-linux-aarch64.so.1" ]; then
    RT1_LOADER="$RT1/lib/ld-linux-aarch64.so.1"
fi

# Build WESTON_MODULE_MAP so libweston and weston locate plugins inside $WESTON_DIR
# regardless of where runtime.sqfs is mounted.
MODULE_MAP=""
for _mod_dir in "$LIBWESTON_PLUGINS" "$WESTON_PLUGINS"; do
    [ -d "$_mod_dir" ] || continue
    for _so in "$_mod_dir"/*.so; do
        [ -e "$_so" ] || continue
        _base=${_so##*/}
        MODULE_MAP="${MODULE_MAP}${_base}=${_so};"
    done
done

# Resolve virtual output dimensions for headless mode.
HEADLESS_W="${WESTON_HEADLESS_WIDTH:-${DISPLAY_WIDTH:-640}}"
HEADLESS_H="${WESTON_HEADLESS_HEIGHT:-${DISPLAY_HEIGHT:-480}}"
if [ -n "${CRUSTY_RESOLUTION:-}" ]; then
    case "$CRUSTY_RESOLUTION" in
        *x*)
            HEADLESS_W=${CRUSTY_RESOLUTION%x*}
            HEADLESS_H=${CRUSTY_RESOLUTION#*x}
            ;;
    esac
fi

case "$SHELL_NAME" in
    kiosk|kiosk-shell.so) SHELL_SO="kiosk-shell.so" ;;
    desktop|desktop-shell.so) SHELL_SO="desktop-shell.so" ;;
    *) SHELL_SO="kiosk-shell.so" ;;
esac

if [ "${CRUSTY_SHOW_CURSOR:-0}" = "1" ]; then
    CURSOR_THEME="${XCURSOR_THEME:-default}"
    CURSOR_SIZE="${XCURSOR_SIZE:-24}"
else
    CURSOR_THEME="none"
    CURSOR_SIZE="${XCURSOR_SIZE:-1}"
fi

# Ensure /tmp/.X11-unix exists if /tmp is writable (non-fatal if pre-created by root).
if [ ! -d /tmp/.X11-unix ] && [ -w /tmp ]; then
    mkdir -m 1777 /tmp/.X11-unix 2>/dev/null || true
fi

SESSION_DIR="$STATE_DIR/session-$$"
mkdir -p "$SESSION_DIR"
chmod 0700 "$SESSION_DIR" 2>/dev/null || true

WAYLAND_SOCKET="wayland-w$$"
printf '%s\n' "$WAYLAND_SOCKET" > "$SESSION_DIR/socket.name"

SESSION_LOG="$SESSION_DIR/weston.log"
SESSION_INI="$SESSION_DIR/weston.ini"
XAUTH_FILE="$SESSION_DIR/Xauthority"
XWAYLAND_WRAPPER="$SESSION_DIR/xwayland-wrapper.sh"
DESKTOP_SHELL_WRAPPER="$SESSION_DIR/desktop-shell-wrapper.sh"

# Generate a private per-session MIT-MAGIC-COOKIE-1 Xauthority file (mode 0600).
# On Gizlet OS (gizlet/os#180), per-app UIDs (20000+) have no /etc/passwd entry,
# so Xwayland's default SI:localuser lookup fails without explicit cookie auth.
# Wire format (libXau): FamilyWild (0xffff), empty addr, empty display number,
# "MIT-MAGIC-COOKIE-1" (len 18), 16 random bytes from /dev/urandom.
(
    umask 077
    printf '\377\377\000\000\000\000\000\022MIT-MAGIC-COOKIE-1\000\020'
    dd if=/dev/urandom bs=16 count=1 2>/dev/null
) > "$XAUTH_FILE"
chmod 0600 "$XAUTH_FILE"
_xauth_bytes=$(wc -c < "$XAUTH_FILE" | tr -d '[:space:]')
if [ "$_xauth_bytes" != "44" ]; then
    echo "westonwrap.sh: failed to generate 44-byte Xauthority cookie (got $_xauth_bytes bytes)" >&2
    exit 1
fi

# Generate Runtime 1-aware xkbcomp and Xwayland launchers so Weston's xwayland.so
# spawns Xwayland and xkbcomp using Runtime 1 glibc/Mesa and bundled XKB data,
# regardless of where runtime.sqfs is mounted or host /usr/bin contents.
SESSION_BIN="$SESSION_DIR/bin"
mkdir -p "$SESSION_BIN"
chmod 0700 "$SESSION_BIN"

_q_ld=$(sh_quote "$WESTON_LD_PATH")
_q_sess_bin=$(sh_quote "$SESSION_BIN")
_q_bin_dir=$(sh_quote "$WESTON_DIR/usr/bin")
_q_xkb=$(sh_quote "$WESTON_DIR/usr/share/X11/xkb")
_q_xloc=$(sh_quote "$WESTON_DIR/usr/share/X11/locale")
_q_xerr=$(sh_quote "$WESTON_DIR/usr/share/X11/XErrorDB")
_q_xauth=$(sh_quote "$XAUTH_FILE")
_q_xw=$(sh_quote "$WESTON_DIR/usr/bin/Xwayland")
_q_xkbcomp=$(sh_quote "$WESTON_DIR/usr/bin/xkbcomp")
_q_data=$(sh_quote "$WESTON_DIR/usr/share/weston")
{
    printf '#!/bin/sh\n'
    printf 'export LD_LIBRARY_PATH=%s\n' "$_q_ld"
    if [ -n "$RT1_LOADER" ]; then
        _q_loader=$(sh_quote "$RT1_LOADER")
        printf 'exec %s --library-path %s %s "$@"\n' "$_q_loader" "$_q_ld" "$_q_xkbcomp"
    else
        printf 'exec %s "$@"\n' "$_q_xkbcomp"
    fi
} > "$SESSION_BIN/xkbcomp"
chmod 0700 "$SESSION_BIN/xkbcomp"

{
    printf '#!/bin/sh\n'
    printf 'export LD_LIBRARY_PATH=%s\n' "$_q_ld"
    printf 'export PATH=%s:%s:"$PATH"\n' "$_q_sess_bin" "$_q_bin_dir"
    printf 'export XKB_CONFIG_ROOT=%s\n' "$_q_xkb"
    printf 'export XLOCALEDIR=%s\n' "$_q_xloc"
    printf 'export XERRORDB=%s\n' "$_q_xerr"
    if [ -n "$RT1_LOADER" ]; then
        _q_loader=$(sh_quote "$RT1_LOADER")
        printf 'exec %s --library-path %s %s "$@" -auth %s -xkbdir %s\n' \
            "$_q_loader" "$_q_ld" "$_q_xw" "$_q_xauth" "$_q_xkb"
    else
        printf 'exec %s "$@" -auth %s -xkbdir %s\n' "$_q_xw" "$_q_xauth" "$_q_xkb"
    fi
} > "$XWAYLAND_WRAPPER"
chmod 0700 "$XWAYLAND_WRAPPER"

if [ -x "$WESTON_DIR/usr/libexec/weston-desktop-shell" ]; then
    _q_ds=$(sh_quote "$WESTON_DIR/usr/libexec/weston-desktop-shell")
    {
        printf '#!/bin/sh\n'
        printf 'export LD_LIBRARY_PATH=%s\n' "$_q_ld"
        printf 'export WESTON_DATA_DIR=%s\n' "$_q_data"
        if [ -n "$RT1_LOADER" ]; then
            _q_loader=$(sh_quote "$RT1_LOADER")
            printf 'exec %s --library-path %s %s "$@"\n' "$_q_loader" "$_q_ld" "$_q_ds"
        else
            printf 'exec %s "$@"\n' "$_q_ds"
        fi
    } > "$DESKTOP_SHELL_WRAPPER"
    chmod 0700 "$DESKTOP_SHELL_WRAPPER"
fi

XWAYLAND_ENABLED=true
if [ "${WESTON_DISABLE_XWAYLAND:-0}" = "1" ]; then
    XWAYLAND_ENABLED=false
fi

{
    printf '[core]\n'
    printf 'shell=%s\n' "$SHELL_SO"
    printf 'xwayland=%s\n' "$XWAYLAND_ENABLED"
    printf 'idle-time=0\n'
    printf 'require-input=false\n\n'
    printf '[shell]\n'
    printf 'cursor-theme=%s\n' "$CURSOR_THEME"
    printf 'cursor-size=%s\n' "$CURSOR_SIZE"
    printf 'locking=false\n'
    if [ "$SHELL_SO" = "desktop-shell.so" ] && [ -x "$DESKTOP_SHELL_WRAPPER" ]; then
        printf 'client=%s\n' "$DESKTOP_SHELL_WRAPPER"
    fi
    printf '\n[kiosk-shell]\n\n'
    printf '[xwayland]\n'
    printf 'path=%s\n\n' "$XWAYLAND_WRAPPER"
    printf '[libinput]\n'
    printf 'enable-tap=false\n'
} > "$SESSION_INI"

WESTON_PID=""
WESTON_PGID=""
APP_PID=""
APP_PGID=""
KEEP_RUNNING=0
EXIT_CODE=0

cleanup_on_exit() {
    _saved=$?
    trap - EXIT INT TERM HUP
    if [ "$KEEP_RUNNING" -eq 1 ]; then
        exit "$_saved"
    fi
    if [ -n "$APP_PID" ]; then
        terminate_pid_tree "$APP_PID" "$APP_PGID"
    fi
    if [ -n "$WESTON_PID" ]; then
        terminate_pid_tree "$WESTON_PID" "$WESTON_PGID"
    fi
    rm -f "$XDG_RUNTIME_DIR/$WAYLAND_SOCKET" "$XDG_RUNTIME_DIR/$WAYLAND_SOCKET.lock"
    rm -rf "$SESSION_DIR"
    if [ -f "$STATE_DIR/active.pid" ]; then
        _active=$(cat "$STATE_DIR/active.pid" 2>/dev/null || true)
        if [ "$_active" = "$WESTON_PID" ]; then
            rm -f "$STATE_DIR/active.pid" "$STATE_DIR/active.pgid" "$STATE_DIR/active.env"
        fi
    fi
    exit "$_saved"
}

on_signal() {
    _sig=$1
    KEEP_RUNNING=0
    exit $((128 + _sig))
}

trap cleanup_on_exit EXIT
trap 'on_signal 1' HUP
trap 'on_signal 2' INT
trap 'on_signal 15' TERM

has_drm_device() {
    for _card in /dev/dri/card*; do
        if [ -c "$_card" ]; then
            return 0
        fi
    done
    return 1
}

has_accessible_drm() {
    for _card in /dev/dri/card*; do
        if [ -c "$_card" ] && [ -r "$_card" ] && [ -w "$_card" ]; then
            return 0
        fi
    done
    return 1
}

has_accessible_seatd() {
    _sock="${SEATD_SOCK:-/run/seatd.sock}"
    [ -S "$_sock" ] && [ -w "$_sock" ]
}

should_try_drm() {
    has_accessible_drm && return 0
    has_accessible_seatd && return 0
    if has_drm_device && [ -n "${LIBSEAT_BACKEND:-}" ] && [ "${LIBSEAT_BACKEND:-}" != "noop" ]; then
        return 0
    fi
    return 1
}

start_weston_once() {
    _try_backend=$1
    _try_renderer=$2
    _try_seat=$3

    rm -f "$SESSION_LOG" "$XDG_RUNTIME_DIR/$WAYLAND_SOCKET" "$XDG_RUNTIME_DIR/$WAYLAND_SOCKET.lock"

    set -- \
        --config="$SESSION_INI" \
        --socket="$WAYLAND_SOCKET" \
        --log="$SESSION_LOG" \
        --shell="$SHELL_SO" \
        --idle-time=0

    if [ "$XWAYLAND_ENABLED" = "true" ]; then
        set -- "$@" --xwayland
        if [ "$SHELL_SO" = "kiosk-shell.so" ]; then
            set -- "$@" --no-xwm-decorations
        fi
    fi

    case "$_try_backend" in
        drm)
            set -- "$@" --backend=drm-backend.so --continue-without-input
            case "$_try_renderer" in
                gl|pixman|vulkan) set -- "$@" "--renderer=$_try_renderer" ;;
                noop) set -- "$@" --renderer=pixman ;;
            esac
            ;;
        headless)
            set -- "$@" --backend=headless-backend.so "--width=$HEADLESS_W" "--height=$HEADLESS_H"
            if [ "${WESTON_NO_HEADLESS_INPUT:-0}" != "1" ]; then
                set -- "$@" --fake-seat
            fi
            case "$_try_renderer" in
                auto|noop) set -- "$@" --renderer=noop ;;
                gl|pixman|vulkan) set -- "$@" "--renderer=$_try_renderer" ;;
            esac
            ;;
        wayland)
            set -- "$@" --backend=wayland-backend.so "--width=$HEADLESS_W" "--height=$HEADLESS_H"
            case "$_try_renderer" in
                gl|pixman|vulkan) set -- "$@" "--renderer=$_try_renderer" ;;
            esac
            ;;
        *)
            echo "westonwrap.sh: unsupported backend '$_try_backend'" >&2
            return 1
            ;;
    esac

    _egl_dirs="${__EGL_VENDOR_LIBRARY_DIRS:-$RT1/share/glvnd/egl_vendor.d}"
    if [ -z "$G31_GENERATION" ]; then
        export LIBGL_DRIVERS_PATH="${LIBGL_DRIVERS_PATH:-$RT1/lib/dri}"
        export GBM_BACKENDS_PATH="${GBM_BACKENDS_PATH:-$RT1/lib/gbm}"
    fi
    _vk_files="${VK_DRIVER_FILES:-$RT1/share/vulkan/icd.d/panfrost_icd.json:$RT1/share/vulkan/icd.d/lvp_icd.json}"
    _fc_file="${FONTCONFIG_FILE:-$WESTON_DIR/etc/fonts/fonts.conf}"
    _fc_path="${FONTCONFIG_PATH:-$WESTON_DIR/etc/fonts}"
    _xdg_cache="${XDG_CACHE_HOME:-$XDG_RUNTIME_DIR/cache}"
    mkdir -p "$_xdg_cache" 2>/dev/null || true

    _setsid_prefix=""
    if command -v setsid >/dev/null 2>&1; then
        _setsid_prefix="setsid"
    fi

    if [ -n "$RT1_LOADER" ]; then
        $_setsid_prefix env \
            LD_LIBRARY_PATH="$WESTON_LD_PATH" \
            WESTON_MODULE_MAP="$MODULE_MAP" \
            WESTON_DATA_DIR="$WESTON_DIR/usr/share/weston" \
            WESTON_CONFIG_FILE="$SESSION_INI" \
            XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" \
            XDG_CACHE_HOME="$_xdg_cache" \
            XKB_CONFIG_ROOT="$WESTON_DIR/usr/share/X11/xkb" \
            XLOCALEDIR="$WESTON_DIR/usr/share/X11/locale" \
            XERRORDB="$WESTON_DIR/usr/share/X11/XErrorDB" \
            FONTCONFIG_FILE="$_fc_file" \
            FONTCONFIG_PATH="$_fc_path" \
            LIBSEAT_BACKEND="$_try_seat" \
            SEATD_VTBOUND="${SEATD_VTBOUND:-0}" \
            __EGL_VENDOR_LIBRARY_DIRS="$_egl_dirs" \
            VK_DRIVER_FILES="$_vk_files" \
            "$RT1_LOADER" --library-path "$WESTON_LD_PATH" "$WESTON_BIN" "$@" >"$SESSION_DIR/weston.stderr.log" 2>&1 &
    else
        $_setsid_prefix env \
            LD_LIBRARY_PATH="$WESTON_LD_PATH" \
            WESTON_MODULE_MAP="$MODULE_MAP" \
            WESTON_DATA_DIR="$WESTON_DIR/usr/share/weston" \
            WESTON_CONFIG_FILE="$SESSION_INI" \
            XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" \
            XDG_CACHE_HOME="$_xdg_cache" \
            XKB_CONFIG_ROOT="$WESTON_DIR/usr/share/X11/xkb" \
            XLOCALEDIR="$WESTON_DIR/usr/share/X11/locale" \
            XERRORDB="$WESTON_DIR/usr/share/X11/XErrorDB" \
            FONTCONFIG_FILE="$_fc_file" \
            FONTCONFIG_PATH="$_fc_path" \
            LIBSEAT_BACKEND="$_try_seat" \
            SEATD_VTBOUND="${SEATD_VTBOUND:-0}" \
            __EGL_VENDOR_LIBRARY_DIRS="$_egl_dirs" \
            VK_DRIVER_FILES="$_vk_files" \
            "$WESTON_BIN" "$@" >"$SESSION_DIR/weston.stderr.log" 2>&1 &
    fi
    WESTON_PID=$!
    WESTON_PGID=""
    if [ -n "$_setsid_prefix" ]; then
        WESTON_PGID=$WESTON_PID
        printf '%s\n' "$WESTON_PGID" > "$SESSION_DIR/weston.pgid"
        printf '%s\n' "$WESTON_PGID" > "$STATE_DIR/active.pgid"
    fi
    printf '%s\n' "$WESTON_PID" > "$SESSION_DIR/weston.pid"
    printf '%s\n' "$WESTON_PID" > "$STATE_DIR/active.pid"

    # Wait for the Wayland socket to come up (up to 10s).
    _i=0
    while [ "$_i" -lt 200 ]; do
        if ! is_alive_non_zombie "$WESTON_PID"; then
            wait "$WESTON_PID" 2>/dev/null || true
            WESTON_PID=""
            WESTON_PGID=""
            return 1
        fi
        if [ -S "$XDG_RUNTIME_DIR/$WAYLAND_SOCKET" ]; then
            break
        fi
        sleep 0.05
        _i=$((_i + 1))
    done

    if [ ! -S "$XDG_RUNTIME_DIR/$WAYLAND_SOCKET" ]; then
        terminate_pid_tree "$WESTON_PID" "$WESTON_PGID"
        WESTON_PID=""
        WESTON_PGID=""
        return 1
    fi

    # Wait briefly for xwayland.so to register the X11 listening display in weston.log.
    XWAYLAND_DISPLAY=""
    if [ "$XWAYLAND_ENABLED" = "true" ]; then
        _j=0
        while [ "$_j" -lt 60 ]; do
            if [ -f "$SESSION_LOG" ]; then
                _dline=$(sed -n 's/.*xserver listening on display \(:[0-9][0-9]*\).*/\1/p' "$SESSION_LOG" | head -n 1 || true)
                if [ -n "$_dline" ]; then
                    XWAYLAND_DISPLAY=$_dline
                    break
                fi
            fi
            if ! is_alive_non_zombie "$WESTON_PID"; then
                WESTON_PID=""
                WESTON_PGID=""
                return 1
            fi
            sleep 0.05
            _j=$((_j + 1))
        done
    fi

    return 0
}

ALLOW_HEADLESS_FALLBACK="${WESTONWRAP_HEADLESS_FALLBACK:-0}"
EFF_BACKEND="$BACKEND"
if [ "$EFF_BACKEND" = "auto" ]; then
    ALLOW_HEADLESS_FALLBACK=1
    if should_try_drm; then
        EFF_BACKEND="drm"
    else
        EFF_BACKEND="headless"
    fi
elif [ "$EFF_BACKEND" = "drm" ] && ! should_try_drm; then
    ALLOW_HEADLESS_FALLBACK=1
fi

STARTED=0
if [ "$EFF_BACKEND" = "drm" ]; then
    if [ -n "${LIBSEAT_BACKEND:-}" ]; then
        _seat_candidates="$LIBSEAT_BACKEND"
    elif has_accessible_seatd; then
        _seat_candidates="seatd builtin noop"
    else
        _seat_candidates="builtin noop"
    fi
    for _seat in $_seat_candidates; do
        if start_weston_once drm "$RENDERER" "$_seat"; then
            STARTED=1
            break
        fi
    done
    if [ "$STARTED" -eq 0 ] && [ "$ALLOW_HEADLESS_FALLBACK" = "1" ]; then
        echo "westonwrap.sh: DRM backend unavailable; falling back to headless backend" >&2
        if start_weston_once headless "$RENDERER" "${LIBSEAT_BACKEND:-noop}"; then
            STARTED=1
        fi
    fi
elif [ "$EFF_BACKEND" = "headless" ]; then
    if start_weston_once headless "$RENDERER" "${LIBSEAT_BACKEND:-noop}"; then
        STARTED=1
    fi
elif [ "$EFF_BACKEND" = "wayland" ]; then
    if start_weston_once wayland "$RENDERER" "${LIBSEAT_BACKEND:-noop}"; then
        STARTED=1
    fi
else
    echo "westonwrap.sh: unknown backend '$EFF_BACKEND'" >&2
    exit 2
fi

if [ "$STARTED" -eq 0 ]; then
    echo "westonwrap.sh: failed to start Weston ($EFF_BACKEND)" >&2
    if [ -f "$SESSION_LOG" ]; then
        cat "$SESSION_LOG" >&2
    fi
    exit 1
fi

# Record active session environment for detached mode and cleanup.
{
    printf 'WESTON_PID=%s\n' "$(sh_quote "$WESTON_PID")"
    printf 'XDG_RUNTIME_DIR=%s\n' "$(sh_quote "$XDG_RUNTIME_DIR")"
    printf 'WAYLAND_DISPLAY=%s\n' "$(sh_quote "$WAYLAND_SOCKET")"
    printf 'DISPLAY=%s\n' "$(sh_quote "${XWAYLAND_DISPLAY:-}")"
    printf 'XAUTHORITY=%s\n' "$(sh_quote "$XAUTH_FILE")"
    printf 'SESSION_DIR=%s\n' "$(sh_quote "$SESSION_DIR")"
} > "$STATE_DIR/active.env"

if [ "$HAS_CMD" -eq 0 ]; then
    KEEP_RUNNING=1
    exit 0
fi

# Assemble app-only library/preload/PATH environment (honoring WRAPPED_* PortMaster vars).
# Keep Runtime 1 first so glibc, Mesa EGL/GLES/GBM/DRM, ALSA, and SDL2 always resolve
# from Runtime 1, while gl4es and WRAPPED_LIBRARY_PATH take precedence over westonpack libs.
_app_mid="$WESTON_PLUGINS:$LIBWESTON_PLUGINS:$WESTON_LIB"
if [ -n "${LD_LIBRARY_PATH:-}" ]; then
    _app_mid="$_app_mid:$LD_LIBRARY_PATH"
fi
if [ -n "${WRAPPED_LIBRARY_PATH_PANFROST:-}" ]; then
    _app_mid="$WRAPPED_LIBRARY_PATH_PANFROST:$_app_mid"
fi
if [ -n "${WRAPPED_LIBRARY_PATH:-}" ]; then
    _app_mid="$WRAPPED_LIBRARY_PATH:$_app_mid"
fi

APP_PATH="$WESTON_DIR/usr/bin:${PATH:-/usr/bin:/bin}"
if [ -n "${WRAPPED_PATH:-}" ]; then
    APP_PATH="$WRAPPED_PATH:$APP_PATH"
fi

APP_LD_PRELOAD="${LD_PRELOAD:-}"
if [ -n "${WRAPPED_PRELOAD:-}" ]; then
    if [ -n "$APP_LD_PRELOAD" ]; then
        APP_LD_PRELOAD="$WRAPPED_PRELOAD:$APP_LD_PRELOAD"
    else
        APP_LD_PRELOAD="$WRAPPED_PRELOAD"
    fi
fi

# Apply GL mode overrides for the wrapped application only.
APP_LIBGL_ALWAYS_SOFTWARE="${LIBGL_ALWAYS_SOFTWARE:-}"
APP_GALLIUM_DRIVER="${GALLIUM_DRIVER:-}"
APP_MESA_OVERRIDE="${MESA_LOADER_DRIVER_OVERRIDE:-}"
APP_LIBGL_ES="${LIBGL_ES:-}"
APP_LIBGL_FB="${LIBGL_FB:-}"
case "$GL_LIB" in
    llvmpipe)
        APP_LIBGL_ALWAYS_SOFTWARE=1
        APP_GALLIUM_DRIVER=llvmpipe
        ;;
    zink)
        APP_MESA_OVERRIDE=zink
        ;;
    gl4es|crusty_glx_gl4es)
        if [ -d /usr/lib/gl4es ]; then
            _app_mid="/usr/lib/gl4es:$_app_mid"
            APP_LIBGL_ES="${APP_LIBGL_ES:-2}"
            APP_LIBGL_FB="${APP_LIBGL_FB:-3}"
        fi
        ;;
esac

if [ -n "$G31_GENERATION" ] && [ "${G31_DIAGNOSTIC:-0}" != 1 ]; then
    # The matching GLVND and GLX vendor must take precedence over bundled
    # application libraries just as the base runtime already does.
    APP_LD_LIBRARY_PATH="$RT1/lib:$WESTON_LIB:$_app_mid"
elif [ -d "$RT1/lib" ]; then
    APP_LD_LIBRARY_PATH="$RT1/lib:$_app_mid"
else
    APP_LD_LIBRARY_PATH="$_app_mid"
fi

# Run the wrapped command in its own process group (when setsid is available)
# and wait on it so signals trigger our trap and clean up the entire app tree.
_app_setsid=""
if command -v setsid >/dev/null 2>&1; then
    _app_setsid="setsid"
fi
(
    export XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR"
    export WAYLAND_DISPLAY="$WAYLAND_SOCKET"
    if [ -n "${XWAYLAND_DISPLAY:-}" ]; then
        export DISPLAY="$XWAYLAND_DISPLAY"
        export XAUTHORITY="$XAUTH_FILE"
    fi
    export LD_LIBRARY_PATH="$APP_LD_LIBRARY_PATH"
    export PATH="$APP_PATH"
    if [ -n "$APP_LD_PRELOAD" ]; then
        export LD_PRELOAD="$APP_LD_PRELOAD"
    fi
    export XKB_CONFIG_ROOT="$WESTON_DIR/usr/share/X11/xkb"
    export XLOCALEDIR="$WESTON_DIR/usr/share/X11/locale"
    export XERRORDB="$WESTON_DIR/usr/share/X11/XErrorDB"
    export FONTCONFIG_FILE="${FONTCONFIG_FILE:-$WESTON_DIR/etc/fonts/fonts.conf}"
    export FONTCONFIG_PATH="${FONTCONFIG_PATH:-$WESTON_DIR/etc/fonts}"
    export __EGL_VENDOR_LIBRARY_DIRS="${__EGL_VENDOR_LIBRARY_DIRS:-$RT1/share/glvnd/egl_vendor.d}"
    if [ -z "$G31_GENERATION" ]; then
        export LIBGL_DRIVERS_PATH="${LIBGL_DRIVERS_PATH:-$RT1/lib/dri}"
        export GBM_BACKENDS_PATH="${GBM_BACKENDS_PATH:-$RT1/lib/gbm}"
    fi
    export VK_DRIVER_FILES="${VK_DRIVER_FILES:-$RT1/share/vulkan/icd.d/panfrost_icd.json:$RT1/share/vulkan/icd.d/lvp_icd.json}"
    [ -n "$APP_LIBGL_ALWAYS_SOFTWARE" ] && export LIBGL_ALWAYS_SOFTWARE="$APP_LIBGL_ALWAYS_SOFTWARE"
    [ -n "$APP_GALLIUM_DRIVER" ] && export GALLIUM_DRIVER="$APP_GALLIUM_DRIVER"
    [ -n "$APP_MESA_OVERRIDE" ] && export MESA_LOADER_DRIVER_OVERRIDE="$APP_MESA_OVERRIDE"
    [ -n "$APP_LIBGL_ES" ] && export LIBGL_ES="$APP_LIBGL_ES"
    [ -n "$APP_LIBGL_FB" ] && export LIBGL_FB="$APP_LIBGL_FB"
    exec $_app_setsid env "$@"
) &
APP_PID=$!
if [ -n "$_app_setsid" ]; then
    APP_PGID=$APP_PID
fi

set +e
wait "$APP_PID"
EXIT_CODE=$?
set -e
# Clean up any surviving background children spawned by the wrapped app
# (for example, a SIGTERM-ignoring child reparented after the parent exited)
# before clearing APP_PID.
if [ -n "$APP_PGID" ]; then
    terminate_pid_tree "$APP_PID" "$APP_PGID"
fi
APP_PID=""
APP_PGID=""

exit "$EXIT_CODE"
