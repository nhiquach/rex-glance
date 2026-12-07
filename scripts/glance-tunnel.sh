#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: ./scripts/glance-tunnel.sh <host> [options]
  --remote-socket PATH   Remote Unix socket (default: ~/.cache/rex-glance/hud.sock)
  --local-socket PATH    Local Mac HUD socket (default: ~/Library/Caches/RexGlance/hud.sock)
  --session SESSION      Rex session to host the tunnel block
  --mode auto|rex|ssh    Transport (default: auto, prefers Rex when available)
  --install-remote       Install glance-remote in ~/.local/bin on the host over SSH
  --help                 Show usage

The tunnel runs in the foreground. Quote paths starting with ~/ to expand
them on the intended machine.
EOF
}

fail() {
    printf 'glance-tunnel: %s\n' "$*" >&2
    exit 1
}

usage_error() {
    printf 'glance-tunnel: %s\n' "$*" >&2
    usage >&2
    exit 2
}

quote_remote() {
    # Quote a value for the remote POSIX shell, including any literal single quotes.
    local escaped_quote="'\\''"
    printf "'%s'" "${1//\'/$escaped_quote}"
}

HOST=
DEFAULT_REMOTE_SOCKET='~/.cache/rex-glance/hud.sock'
REMOTE_SOCKET=$DEFAULT_REMOTE_SOCKET
LOCAL_SOCKET="$HOME/Library/Caches/RexGlance/hud.sock"
SESSION=
MODE=auto
INSTALL_REMOTE=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --install-remote) INSTALL_REMOTE=true; shift ;;
        --remote-socket|--local-socket|--session|--mode)
            if [[ $# -lt 2 || -z $2 || $2 == --* ]]; then
                usage_error "$1 requires a value."
            fi
            case "$1" in
                --remote-socket) REMOTE_SOCKET=$2 ;;
                --local-socket) LOCAL_SOCKET=$2 ;;
                --session) SESSION=$2 ;;
                --mode) MODE=$2 ;;
            esac
            shift 2
            ;;
        -*) usage_error "Unknown option '$1'." ;;
        *)
            [[ -z $HOST ]] || usage_error "Expected one host."
            HOST=$1
            shift
            ;;
    esac
done

[[ -n $HOST && $HOST != *[[:space:]]* ]] || usage_error "Provide a host alias or address."
case "$MODE" in
    auto|rex|ssh) ;;
    *) usage_error "--mode must be auto, rex, or ssh." ;;
esac
case "$REMOTE_SOCKET" in
    /*|'~/'*) ;;
    *) usage_error "--remote-socket must be absolute or start with ~/." ;;
esac
case "$LOCAL_SOCKET" in
    '~/'*) LOCAL_SOCKET="$HOME/${LOCAL_SOCKET:2}" ;;
    /*) ;;
    *) LOCAL_SOCKET="$PWD/$LOCAL_SOCKET" ;;
esac
for path in "$REMOTE_SOCKET" "$LOCAL_SOCKET"; do
    case "$path" in
        *:*) usage_error "Socket paths cannot contain colons." ;;
        */|*$'\n'*|*$'\r'*) usage_error "Provide a socket filename without a trailing slash or newline." ;;
    esac
done

REX=
if [[ $MODE != ssh ]]; then
    REX=$(command -v rex || true)
    if [[ -z $REX ]]; then
        bundled_rex="$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
        if [[ -x $bundled_rex ]]; then
            REX=$bundled_rex
        fi
    fi
    if [[ -n $REX ]] && "$REX" forward new --help >/dev/null 2>&1; then
        MODE=rex
    elif [[ $MODE == rex ]]; then
        fail "Rex with 'forward new' is unavailable. Install Rex 1.0.1 or use --mode ssh."
    else
        MODE=ssh
    fi
fi

if [[ ! -S $LOCAL_SOCKET ]]; then
    printf 'HUD socket is missing at %s. Open Rex Glance.app on your Mac before pinging.\n' "$LOCAL_SOCKET" >&2
fi
if [[ $MODE == ssh && -n $SESSION ]]; then
    printf 'The --session option applies to Rex mode.\n' >&2
fi

if $INSTALL_REMOTE; then
    SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    ssh "$HOST" 'mkdir -p ~/.local/bin && cat > ~/.local/bin/glance-remote && chmod +x ~/.local/bin/glance-remote' \
        < "$SCRIPT_DIR/glance-remote"
fi

if [[ $MODE == ssh ]]; then
    # Resolve ~/ on the destination, ensure the parent directory exists, and
    # unlink any stale Unix socket left behind by an earlier SSH forward
    # (OpenSSH sshd defaults to StreamLocalBindUnlink no).
    read -r -d '' remote_path_command <<'EOF' || true
case "$remote_socket" in
    "~/"*) remote_socket="$HOME/${remote_socket#??}" ;;
esac
parent=${remote_socket%/*}
mkdir -p "${parent:-/}" || exit 1
if [ -S "$remote_socket" ]; then
    if command -v python3 >/dev/null 2>&1; then
        python3 -c '
import errno, os, socket, sys
path = sys.argv[1]
sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.settimeout(1.0)
try:
    sock.connect(path)
except OSError as err:
    if err.errno in (errno.ECONNREFUSED, errno.ENOENT):
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
    else:
        sys.stderr.write(f"Cannot probe remote socket {path}: {err}\n")
        sys.exit(1)
else:
    sock.close()
    sys.stderr.write(f"Remote socket {path} is already active.\n")
    sys.exit(1)
' "$remote_socket" || exit 1
    else
        printf 'Remote socket already exists at %s and python3 is unavailable to check whether it is stale. Remove it manually or enable StreamLocalBindUnlink yes in sshd_config.\n' "$remote_socket" >&2
        exit 1
    fi
elif [ -e "$remote_socket" ] || [ -L "$remote_socket" ]; then
    printf 'Remote socket path exists and is not a socket: %s\n' "$remote_socket" >&2
    exit 1
fi
printf '%s\n' "$remote_socket"
EOF
    expanded_socket=$(ssh -n "$HOST" "remote_socket=$(quote_remote "$REMOTE_SOCKET"); $remote_path_command")
    case "$expanded_socket" in
        *:*|*$'\n'*|*$'\r'*) fail "SSH returned an invalid remote socket path." ;;
        /*) ;;
        *) fail "SSH did not return an absolute remote socket path." ;;
    esac
fi

printf 'Forwarding %s on %s to %s via %s. Keep this terminal open.\n' "$REMOTE_SOCKET" "$HOST" "$LOCAL_SOCKET" "$MODE"
printf 'On the remote host:\n  export GLANCE_SERVER=%q\n' "$HOST"
if [[ $REMOTE_SOCKET != "$DEFAULT_REMOTE_SOCKET" ]]; then
    # Preserve a literal ~/ for glance-remote to expand itself.
    printf '  export GLANCE_SOCKET=%q\n' "$REMOTE_SOCKET"
fi
cat <<'EOF'
  glance-remote ping
  glance-remote review src/app.ts --question "Looks good?" --wait --json
EOF

if [[ $MODE == rex ]]; then
    if [[ -n $SESSION ]]; then
        exec "$REX" -S "$HOST" forward new -R "$REMOTE_SOCKET:$LOCAL_SOCKET" -s "$SESSION"
    fi
    exec "$REX" -S "$HOST" forward new -R "$REMOTE_SOCKET:$LOCAL_SOCKET"
fi

exec ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
    -o StreamLocalBindUnlink=yes -R "$expanded_socket:$LOCAL_SOCKET" "$HOST"
