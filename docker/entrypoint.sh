#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
if [ "$#" -gt 0 ]; then
    shift
fi
EXTRA_ARGS=("$@")

DATA_DIR="${DATA_DIR:-/var/lib/imessage/data}"
XDG_DATA_HOME="${XDG_DATA_HOME:-/var/lib/imessage/xdg-data}"
XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-/var/lib/imessage/xdg-config}"
APPLE_YAML_PATH="${APPLE_YAML_PATH:-}"
BBCTL_CONFIG_IMPORT="${BBCTL_CONFIG_IMPORT:-}"
BRIDGE_STATE_IMPORT_DIR="${BRIDGE_STATE_IMPORT_DIR:-}"
BRIDGE_NAME="${BRIDGE_NAME:-sh-imessage}"

BBCTL_REPO="${BBCTL_REPO:-https://github.com/lrhodin/imessage.git}"
BBCTL_BRANCH="${BBCTL_BRANCH:-master}"
BBCTL_RUNTIME_DIR="${BBCTL_RUNTIME_DIR:-$DATA_DIR/bbctl-runtime}"
BBCTL_SRC_DIR="${BBCTL_SRC_DIR:-$BBCTL_RUNTIME_DIR/src}"
BBCTL_RUNTIME_BIN="${BBCTL_RUNTIME_BIN:-$BBCTL_RUNTIME_DIR/bbctl}"

BRIDGE_BIN="${BRIDGE_BIN:-/usr/local/bin/mautrix-imessage-v2}"
PACKAGED_BBCTL_BIN="${PACKAGED_BBCTL_BIN:-/usr/local/bin/bbctl}"
APPLE_PREFILL_TOOL="${APPLE_PREFILL_TOOL:-/usr/local/bin/apple-prefill}"

CONFIG_FILE="$DATA_DIR/config.yaml"
SESSION_DIR="$XDG_DATA_HOME/mautrix-imessage"
TRUSTEDPEERS_FILE="$SESSION_DIR/trustedpeers.plist"

log() {
    printf '[docker-bootstrap] %s\n' "$*" >&2
}

warn() {
    printf '[docker-bootstrap] WARNING: %s\n' "$*" >&2
}

die() {
    printf '[docker-bootstrap] ERROR: %s\n' "$*" >&2
    exit 1
}

has_tty() {
    [ -t 0 ] && [ -t 1 ]
}

print_recovery_hint() {
    cat >&2 <<'EOF'
Container is running non-interactively and login/bootstrap is still required.
Run one of the following with a TTY:
  docker compose run --rm imessage init
  docker compose run --rm -it imessage init
EOF
}

ensure_dirs() {
    mkdir -p "$DATA_DIR" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME"
    mkdir -p "$SESSION_DIR" "$XDG_CONFIG_HOME/bbctl" "$DATA_DIR/state"
}

copy_file_if_exists() {
    local src="$1"
    local dst="$2"
    if [ -f "$src" ]; then
        mkdir -p "$(dirname "$dst")"
        cp "$src" "$dst"
        chmod 600 "$dst" || true
        log "Copied $(basename "$src") -> $dst"
    fi
}

copy_dir_contents() {
    local src="$1"
    local dst="$2"
    if [ -d "$src" ]; then
        rm -rf "$dst"
        mkdir -p "$dst"
        cp -a "$src/." "$dst/"
        log "Copied directory $src -> $dst"
    fi
}

current_bbctl_bin() {
    if [ -x "$BBCTL_RUNTIME_BIN" ]; then
        printf '%s' "$BBCTL_RUNTIME_BIN"
    else
        printf '%s' "$PACKAGED_BBCTL_BIN"
    fi
}

bbctl_username() {
    local bbctl_bin="$1"
    "$bbctl_bin" whoami 2>/dev/null | awk 'NF {print $1; exit}' || true
}

always_update_bbctl() {
    if ! command -v git >/dev/null 2>&1; then
        warn "git missing, cannot auto-update bbctl; using packaged binary"
        return 0
    fi
    if ! command -v go >/dev/null 2>&1; then
        warn "go missing, cannot auto-update bbctl; using packaged binary"
        return 0
    fi

    mkdir -p "$BBCTL_RUNTIME_DIR"
    if ! (
        if [ -d "$BBCTL_SRC_DIR/.git" ]; then
            log "Updating bbctl source from $BBCTL_REPO ($BBCTL_BRANCH)"
            git -C "$BBCTL_SRC_DIR" fetch --quiet origin
            git -C "$BBCTL_SRC_DIR" reset --hard --quiet "origin/$BBCTL_BRANCH"
        else
            log "Cloning bbctl source from $BBCTL_REPO ($BBCTL_BRANCH)"
            rm -rf "$BBCTL_SRC_DIR"
            git clone --filter=blob:none --no-checkout --quiet \
                --branch "$BBCTL_BRANCH" "$BBCTL_REPO" "$BBCTL_SRC_DIR"
            git -C "$BBCTL_SRC_DIR" sparse-checkout init --cone
            git -C "$BBCTL_SRC_DIR" sparse-checkout set cmd/bbctl
            git -C "$BBCTL_SRC_DIR" checkout --quiet "$BBCTL_BRANCH"
        fi

        log "Building latest bbctl"
        (cd "$BBCTL_SRC_DIR" && CGO_ENABLED=0 go build -trimpath -o "$BBCTL_RUNTIME_BIN" ./cmd/bbctl/)
    ); then
        warn "Failed to update bbctl from source, falling back to packaged binary"
        return 0
    fi

    chmod +x "$BBCTL_RUNTIME_BIN"
    log "bbctl update complete: $(current_bbctl_bin)"
}

apply_apple_credentials() {
    if [ -z "$APPLE_YAML_PATH" ]; then
        return 0
    fi
    if [ ! -f "$APPLE_YAML_PATH" ]; then
        die "APPLE_YAML_PATH is set but file does not exist: $APPLE_YAML_PATH"
    fi
    if [ ! -x "$APPLE_PREFILL_TOOL" ]; then
        die "apple prefill tool not found: $APPLE_PREFILL_TOOL"
    fi

    log "Applying credentials from apple.yaml: $APPLE_YAML_PATH"
    "$APPLE_PREFILL_TOOL" apply-credentials \
        --apple "$APPLE_YAML_PATH" \
        --data-dir "$DATA_DIR" \
        --xdg-data-home "$XDG_DATA_HOME" \
        --xdg-config-home "$XDG_CONFIG_HOME" \
        --config "$CONFIG_FILE"
}

apply_apple_config_prefill() {
    if [ -z "$APPLE_YAML_PATH" ]; then
        return 0
    fi
    if [ ! -f "$APPLE_YAML_PATH" ]; then
        die "APPLE_YAML_PATH is set but file does not exist: $APPLE_YAML_PATH"
    fi
    if [ ! -x "$APPLE_PREFILL_TOOL" ]; then
        die "apple prefill tool not found: $APPLE_PREFILL_TOOL"
    fi

    log "Applying config prefill from apple.yaml"
    "$APPLE_PREFILL_TOOL" apply-config --apple "$APPLE_YAML_PATH" --config "$CONFIG_FILE"
}

import_bbctl_config() {
    if [ -z "$BBCTL_CONFIG_IMPORT" ]; then
        return 0
    fi

    local src="$BBCTL_CONFIG_IMPORT"
    if [ -d "$src" ]; then
        src="$src/config.json"
    fi
    if [ ! -f "$src" ]; then
        die "BBCTL_CONFIG_IMPORT must be a file or directory containing config.json: $BBCTL_CONFIG_IMPORT"
    fi

    mkdir -p "$XDG_CONFIG_HOME/bbctl"
    cp "$src" "$XDG_CONFIG_HOME/bbctl/config.json"
    chmod 600 "$XDG_CONFIG_HOME/bbctl/config.json" || true
    log "Imported bbctl config from $src"

    local bbctl_bin
    bbctl_bin="$(current_bbctl_bin)"
    if ! "$bbctl_bin" whoami >/dev/null 2>&1; then
        die "Imported bbctl config did not pass validation (bbctl whoami failed)"
    fi
}

import_bridge_state_dir() {
    if [ -z "$BRIDGE_STATE_IMPORT_DIR" ]; then
        return 0
    fi
    if [ ! -d "$BRIDGE_STATE_IMPORT_DIR" ]; then
        die "BRIDGE_STATE_IMPORT_DIR is not a directory: $BRIDGE_STATE_IMPORT_DIR"
    fi

    copy_file_if_exists "$BRIDGE_STATE_IMPORT_DIR/session.json" "$SESSION_DIR/session.json"
    copy_file_if_exists "$BRIDGE_STATE_IMPORT_DIR/keystore.plist" "$SESSION_DIR/keystore.plist"
    copy_file_if_exists "$BRIDGE_STATE_IMPORT_DIR/trustedpeers.plist" "$SESSION_DIR/trustedpeers.plist"

    if [ -f "$BRIDGE_STATE_IMPORT_DIR/config.yaml" ]; then
        cp "$BRIDGE_STATE_IMPORT_DIR/config.yaml" "$CONFIG_FILE"
        chmod 600 "$CONFIG_FILE" || true
        log "Imported bridge config from $BRIDGE_STATE_IMPORT_DIR/config.yaml"
    fi

    if [ -d "$BRIDGE_STATE_IMPORT_DIR/state/anisette" ]; then
        copy_dir_contents "$BRIDGE_STATE_IMPORT_DIR/state/anisette" "$DATA_DIR/state/anisette"
    elif [ -d "$BRIDGE_STATE_IMPORT_DIR/anisette" ]; then
        copy_dir_contents "$BRIDGE_STATE_IMPORT_DIR/anisette" "$DATA_DIR/state/anisette"
    fi
}

needs_bbctl_login() {
    local bbctl_bin="$1"
    local out
    out="$($bbctl_bin whoami 2>&1 || true)"
    if printf '%s' "$out" | grep -qi "not logged in"; then
        return 0
    fi
    local username
    username="$(printf '%s' "$out" | awk 'NF {print $1; exit}')"
    if [ -z "$username" ] || [ "$username" = "null" ]; then
        return 0
    fi
    return 1
}

ensure_bbctl_login() {
    local bbctl_bin="$1"
    if ! needs_bbctl_login "$bbctl_bin"; then
        local username
        username="$(bbctl_username "$bbctl_bin")"
        log "bbctl already logged in as: ${username:-unknown}"
        return 0
    fi

    if ! has_tty; then
        print_recovery_hint
        die "bbctl login required but no TTY is available"
    fi

    log "bbctl login required, starting interactive login"
    "$bbctl_bin" login

    if needs_bbctl_login "$bbctl_bin"; then
        die "bbctl login did not complete successfully"
    fi
}

ensure_config() {
    if [ -f "$CONFIG_FILE" ]; then
        log "Using existing bridge config: $CONFIG_FILE"
        return 0
    fi

    local bbctl_bin
    bbctl_bin="$(current_bbctl_bin)"
    ensure_bbctl_login "$bbctl_bin"

    log "Generating bridge config with bbctl"
    "$bbctl_bin" config --type imessage-v2 -o "$CONFIG_FILE" "$BRIDGE_NAME"

    # Make DB URI absolute under DATA_DIR.
    sed -i "s|uri: file:mautrix-imessage.db|uri: file:$DATA_DIR/mautrix-imessage.db|" "$CONFIG_FILE"
    sed -i "s|uri: sqlite:mautrix-imessage.db|uri: sqlite:$DATA_DIR/mautrix-imessage.db|" "$CONFIG_FILE"
    log "Generated bridge config: $CONFIG_FILE"
}

get_db_path_from_config() {
    python3 - "$CONFIG_FILE" <<'PY'
import sys
import yaml

config_path = sys.argv[1]
try:
    cfg = yaml.safe_load(open(config_path)) or {}
except FileNotFoundError:
    print("")
    raise SystemExit(0)

if not isinstance(cfg, dict):
    print("")
    raise SystemExit(0)

uri = ((cfg.get("database") or {}).get("uri") or "").strip()
path = ""
if uri.startswith("file:"):
    path = uri[5:].split("?", 1)[0]
elif uri.startswith("sqlite:"):
    path = uri[7:].split("?", 1)[0]
print(path)
PY
}

bridge_restore_valid() {
    (cd "$DATA_DIR" && "$BRIDGE_BIN" check-restore >/dev/null 2>&1)
}

bridge_has_db_login() {
    local db_path
    db_path="$(get_db_path_from_config)"
    if [ -z "$db_path" ] || [ ! -f "$db_path" ]; then
        return 1
    fi
    if ! command -v sqlite3 >/dev/null 2>&1; then
        return 1
    fi

    local count
    count="$(sqlite3 "$db_path" "SELECT count(*) FROM user_login;" 2>/dev/null || echo 0)"
    [ "$count" -gt 0 ] 2>/dev/null
}

trustedpeers_has_identity() {
    if [ ! -f "$TRUSTEDPEERS_FILE" ]; then
        return 1
    fi
    grep -q "<key>userIdentity</key>\|<key>user_identity</key>" "$TRUSTEDPEERS_FILE" 2>/dev/null
}

ensure_bridge_login() {
    if bridge_restore_valid; then
        log "Backup session is valid (check-restore=ok); skipping manual bridge login"
        return 0
    fi

    if bridge_has_db_login; then
        if trustedpeers_has_identity; then
            log "Bridge database already has a login and trusted peers state exists"
        else
            warn "Bridge DB has login but trusted peers identity is missing"
        fi
        return 0
    fi

    if ! has_tty; then
        print_recovery_hint
        die "Bridge login required but no TTY is available"
    fi

    log "Running interactive bridge login"
    if [ -n "$APPLE_YAML_PATH" ]; then
        (cd "$DATA_DIR" && MAUTRIX_IMESSAGE_LOGIN_PRESET="$APPLE_YAML_PATH" "$BRIDGE_BIN" login -n -c "$CONFIG_FILE")
    else
        (cd "$DATA_DIR" && "$BRIDGE_BIN" login -n -c "$CONFIG_FILE")
    fi

    if ! bridge_restore_valid && ! bridge_has_db_login; then
        die "Bridge login did not leave a valid restorable session"
    fi
}

bootstrap_state() {
    ensure_dirs
    apply_apple_credentials
    import_bbctl_config
    import_bridge_state_dir
    always_update_bbctl
    ensure_config
    apply_apple_config_prefill
    ensure_bridge_login
}

doctor() {
    ensure_dirs
    local bbctl_bin
    bbctl_bin="$(current_bbctl_bin)"

    echo "mode: doctor"
    echo "data_dir: $DATA_DIR"
    echo "xdg_data_home: $XDG_DATA_HOME"
    echo "xdg_config_home: $XDG_CONFIG_HOME"
    echo "config_file_exists: $([ -f "$CONFIG_FILE" ] && echo yes || echo no)"
    echo "session_json_exists: $([ -f "$SESSION_DIR/session.json" ] && echo yes || echo no)"
    echo "keystore_exists: $([ -f "$SESSION_DIR/keystore.plist" ] && echo yes || echo no)"
    echo "trustedpeers_exists: $([ -f "$TRUSTEDPEERS_FILE" ] && echo yes || echo no)"
    echo "bbctl_bin: $bbctl_bin"

    local username
    username="$(bbctl_username "$bbctl_bin")"
    echo "bbctl_username: ${username:-<none>}"

    if bridge_restore_valid; then
        echo "restore_valid: yes"
    else
        echo "restore_valid: no"
    fi

    if bridge_has_db_login; then
        echo "db_has_login: yes"
    else
        echo "db_has_login: no"
    fi

    if trustedpeers_has_identity; then
        echo "trustedpeers_identity: yes"
    else
        echo "trustedpeers_identity: no"
    fi
}

run_mode() {
    bootstrap_state
    log "Starting bridge"
    cd "$DATA_DIR"
    exec "$BRIDGE_BIN" -n -c "$CONFIG_FILE" "${EXTRA_ARGS[@]}"
}

init_mode() {
    bootstrap_state
    log "Init completed. State is persisted in mounted volumes."
}

usage() {
    cat >&2 <<'EOF'
Usage: entrypoint.sh [run|init|doctor] [extra bridge args...]
  run    Bootstrap then start the bridge (default)
  init   Bootstrap only (interactive when needed)
  doctor Print state/credential diagnostics
EOF
}

case "$MODE" in
    run)
        run_mode
        ;;
    init)
        init_mode
        ;;
    doctor)
        doctor
        ;;
    *)
        usage
        die "Unknown mode: $MODE"
        ;;
esac
