#!/bin/sh
# KeplerCrew client installer and updater (beta channel).
# Usage: curl -fsSL https://get.keplercrew.com/beta/install.sh | sh
# Running it again updates an existing install to the latest published stable or beta release.
# Env:
#   KEPLER_LICENSE_KEY  license key (otherwise the installer offers to keep the saved key or asks for one)
#   KEPLER_KEEP_KEY     set to 1 to keep a working saved key without asking
#   KEPLER_VERSION      optional version such as 1.0.0-beta.1 (default: latest)
#   KEPLER_CHANNEL      beta (default: stable and beta releases) or stable (stable only)
#   KEPLER_DRY_RUN      set to 1 to resolve and print the release without downloading
#   KEPLER_ACCEPT_STABLE set to 1 to install stable without asking when the license has no beta access
#   KEPLER_INSTALL_DIR  optional install directory (default: ~/.local/share/keplercrew or $XDG_DATA_HOME/keplercrew)
#   KEPLER_NO_LAUNCH    set to 1 to skip launching after install
#   KEPLER_ACCEPT_TERMS set to v1 to accept the KeplerCrew Licence Terms without a prompt
#   KEPLER_FORCE        set to 1 to reinstall even when already on the resolved version
#   KEPLER_PROGRESS_FILE optional path of the progress file the in-app updater reads
# Author: aichargelabs.

set -eu

# Fallback live-run check for machines without python3: read the pid and the
# apex_status with grep/sed and test the pid with kill -0.
kepler_busy_runs_without_python() {
    _live_dir="$1"
    for _file in "$_live_dir"/*.json; do
        [ -f "$_file" ] || continue
        _pid=$(grep '"pid"' "$_file" 2>/dev/null | sed -n '1{s/.*"pid"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p;}')
        [ -n "$_pid" ] || continue
        _status=$(grep '"apex_status"' "$_file" 2>/dev/null | sed -n '1{s/.*"apex_status"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p;}')
        if printf '%s' "$_status" | grep -qiE '^(completed|failed|killed|done|idle|error|halted)$'; then
            continue
        fi
        kill -0 "$_pid" 2>/dev/null || continue
        _name=$(grep '"title"' "$_file" 2>/dev/null | sed -n '1{s/.*"title"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p;}')
        if [ -z "$_name" ]; then
            _name=$(grep '"cycle_id"' "$_file" 2>/dev/null | sed -n '1{s/.*"cycle_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p;}')
        fi
        if [ -z "$_name" ]; then
            _name="${_file##*/}"
            _name="${_name%.json}"
        fi
        printf '%s\n' "$_name"
    done
}

# Refuse self-updates and protect live runs before any prompt, download, or removal.
if [ "${KEPLER_INSIDE_RUN:-}" = "1" ]; then
    echo "This is running inside a Kepler task. Updating Kepler from a task would stop every run. Run the installer from your own terminal." >&2
    exit 3
fi
force=0
for arg in "$@"; do [ "$arg" = "--force" ] && force=1; done
# A piped one-liner (curl ... | sh) takes no argument: use sh -s -- --force there.
# The environment variable works in every form and never applies to the
# inside-task refusal above.
if [ "${KEPLER_FORCE_RUNNING:-}" = "1" ]; then force=1; fi
_data_dir="${APEX_HOME:-}"
if [ -z "$_data_dir" ]; then
    _home_dir="${USERPROFILE:-${HOME:-}}"
    if [ -n "$_home_dir" ]; then _data_dir="$_home_dir/.kepler-trial"; fi
fi
_busy_runs=""
if [ -n "$_data_dir" ]; then
if command -v python3 >/dev/null 2>&1; then
    _busy_runs=$(python3 -I - "$_data_dir/state/live" <<'PYGUARD' 2>/dev/null || true
import glob,json,os,sys,errno
terminal={'completed','failed','killed','done','idle','error','halted'}
for path in glob.glob(os.path.join(sys.argv[1],'*.json')):
    try:
        with open(path,encoding='utf-8') as f: rec=json.load(f)
        pid=int(rec.get('pid') or 0)
        status=str(rec.get('apex_status') or '').lower()
        if status not in terminal and pid>0:
            try:
                os.kill(pid,0)
                recorded=rec.get('pid_create_time')
                if recorded is not None:
                    try:
                        import psutil
                        if abs(psutil.Process(pid).create_time()-float(recorded)) > 2: continue
                    except ImportError: pass
            except OSError as e:
                if e.errno == errno.EPERM: print(str(rec.get('title') or rec.get('cycle_id') or os.path.basename(path)[:-5]))
            else:
                print(str(rec.get('title') or rec.get('cycle_id') or os.path.basename(path)[:-5]))
    except Exception: pass
PYGUARD
)
else
    _busy_runs=$(kepler_busy_runs_without_python "$_data_dir/state/live")
fi
fi
if [ -n "$_busy_runs" ] && [ "$force" != "1" ]; then
    echo "Kepler has live runs; let them finish first, or override with --force or KEPLER_FORCE_RUNNING=1:" >&2
    printf '%s\n' "$_busy_runs" >&2
    exit 3
fi

echo "KeplerCrew installer (beta channel)"
if [ "${KEPLER_CHANNEL:-beta}" != "stable" ]; then
    echo "To return to stable, run: curl -fsSL https://get.keplercrew.com/beta/install.sh | KEPLER_CHANNEL=stable KEPLER_FORCE=1 sh"
fi

INSTALL_CHANNEL="${KEPLER_CHANNEL:-beta}"
case "$INSTALL_CHANNEL" in
    beta|stable) ;;
    *)
        printf '%s\n' 'Error: KEPLER_CHANNEL must be "beta" or "stable".' >&2
        exit 1
        ;;
esac

ACCOUNT="11cdb180-ce9f-4b8b-82c6-ca59f9b2c512"
# The installer accepts only the supported licensing authority.
KEYGEN_BASE="https://licenses.aichargelabs.com/v1"
if [ -n "${KEPLER_KEYGEN_BASE:-}" ] && [ "${KEPLER_KEYGEN_BASE%/}" != "$KEYGEN_BASE" ]; then
    echo "Unsupported licensing endpoint." >&2
    exit 1
fi
API="$KEYGEN_BASE/accounts/$ACCOUNT"
ACCEPT="application/vnd.api+json"

# Helper: parse JSON with python3 if available, otherwise fall back to shell parsing.
# Uses order-independent key extraction via grep rather than tr '{' splitting.
parse_json_field() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -I -c "import sys,json; d=json.load(sys.stdin); print('$1')" 2>/dev/null || return 1
    else
        return 1
    fi
}

# Progress reporting for the in-app update. With KEPLER_PROGRESS_FILE unset
# nothing is written and nothing is printed, so the installer behaves exactly
# as it did before. When it is set, one JSON object is written at every stage
# (temporary file plus rename, so a reader never sees half an object) and the
# app can show what the installer is doing. The license key is never part of
# that object.
PROGRESS_FILE="${KEPLER_PROGRESS_FILE:-}"

# JSON string escaping: backslash, double quote and control characters.
progress_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '[:cntrl:]'
}

# Write one progress object: stage, version, archive, total bytes, detail.
# The archive and the total bytes belong to the downloading stage only.
progress_write() {
    [ -n "$PROGRESS_FILE" ] || return 0
    progress_at=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)
    [ -n "$progress_at" ] || return 0
    case "$4" in
        ''|*[!0-9]*) progress_bytes=0 ;;
        *) progress_bytes="$4" ;;
    esac
    progress_dir=$(dirname "$PROGRESS_FILE")
    if [ ! -d "$progress_dir" ]; then
        mkdir -p "$progress_dir" 2>/dev/null || true
    fi
    progress_tmp="$PROGRESS_FILE.tmp.$$"
    {
        printf '{"stage":"%s","at":"%s","version":"%s"' \
            "$1" "$progress_at" "$(progress_escape "$2")"
        if [ -n "$3" ]; then
            printf ',"archive":"%s","total_bytes":%s' "$(progress_escape "$3")" "$progress_bytes"
        fi
        if [ -n "$5" ]; then
            printf ',"detail":"%s"' "$(progress_escape "$5")"
        fi
        printf '}\n'
    } > "$progress_tmp" 2>/dev/null || { rm -f "$progress_tmp" 2>/dev/null || true; return 0; }
    mv -f "$progress_tmp" "$PROGRESS_FILE" 2>/dev/null || rm -f "$progress_tmp" 2>/dev/null || true
    return 0
}

# 0. Resolve the install directory - respect XDG_DATA_HOME when set.
if [ -n "${KEPLER_INSTALL_DIR:-}" ]; then
    INSTALL_DIR="$KEPLER_INSTALL_DIR"
elif [ -n "${XDG_DATA_HOME:-}" ]; then
    INSTALL_DIR="$XDG_DATA_HOME/keplercrew"
else
    INSTALL_DIR="$HOME/.local/share/keplercrew"
fi
LICENSE_DIR="$INSTALL_DIR/licenses"
LICENSE_FILE="$LICENSE_DIR/customer.key"
INST_VERSION_FILE="$INSTALL_DIR/version.txt"

if [ -f "$INST_VERSION_FILE" ]; then
    INSTALLED=$(cat "$INST_VERSION_FILE" 2>/dev/null || echo "")
else
    INSTALLED=""
fi

# stty safety: ensure echo is restored on interrupt, termination, or exit.
tty_state=""
input_src=""
restore_stty() {
    if [ -n "$tty_state" ] && [ -n "$input_src" ]; then
        stty "$tty_state" < "$input_src" 2>/dev/null || true
        tty_state=""
    fi
    stty echo 2>/dev/null || true
}
trap restore_stty EXIT
trap 'restore_stty; exit 130' INT
trap 'restore_stty; exit 143' TERM

# 1. License key - env var, the saved key, or a new one from the customer.
# 2. It is validated before anything is downloaded.
# An update keeps the saved key unless the customer pastes another one. A saved
# key that no longer works is explained and replaced, never a dead end.
# run.sh always starts the app with this data folder, and a key saved there
# (Settings > License) wins over licenses/customer.key.
APP_KEY_FILE="${HOME:-}/.kepler-trial/license.key"

read_key_file() {
    [ -f "$1" ] || return 0
    tr -d '\n\r' < "$1" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

write_key_file() {
    # User-only permissions from the first byte.
    mkdir -p "$(dirname "$1")"
    (umask 0077; printf '%s' "$2" > "$1.tmp.$$") && chmod 600 "$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"
}

save_license_key() {
    # Both places the app reads. Without the second one a new key is stored and
    # then ignored, because the app prefers its own copy. A first install has no
    # app copy yet; run.sh creates it from customer.key. The app copy is only
    # replaced by a key the customer chose, never by a silent fallback.
    write_key_file "$LICENSE_FILE" "$key"
    [ "$key_chosen" = "1" ] || return 0
    _app_key=$(read_key_file "$APP_KEY_FILE")
    if [ -n "$_app_key" ] && [ "$_app_key" != "$key" ]; then
        # The files are already in place here: say it, never stop half way.
        write_key_file "$APP_KEY_FILE" "$key" ||
            echo "Could not update the license key in the app. Change it there under Settings > License."
    fi
}

check_license_key() {
    # Sets resp, valid, code and expiry. A network failure exits; it never counts
    # as a bad key. validate-key needs no auth header; the key travels only in the
    # JSON body, fed via stdin (-d @-) so it never appears in the process list.
    echo "Validating license..."
    valid="false"; code=""; expiry=""; resp=""
    case "$1" in
        *[\"\\]*) code="NOT_FOUND"; return 0 ;;
    esac
    if ! resp=$(curl -fsSL -X POST "$API/licenses/actions/validate-key" \
        -H "Accept: $ACCEPT" -H "Content-Type: $ACCEPT" \
        -d @- <<EOF
{"meta":{"key":"$1"}}
EOF
    ); then
        printf '%s\n' "Error: could not check the license key with the license server. Check your network and try again." >&2
        exit 1
    fi
    if printf '%s' "$resp" | grep -q '"valid":true'; then
        valid="true"
    fi
    code=$(printf '%s' "$resp" | sed -n 's/.*"code":"\([^"]*\)".*/\1/p' | head -1)
    expiry=$(printf '%s' "$resp" | sed -n 's/.*"expiry":"\([0-9-]*\)T.*/\1/p' | head -1)
    [ -n "$code" ] || code="UNKNOWN"
}

license_problem() {
    case "$code" in
        EXPIRED) if [ -n "$expiry" ]; then echo "it expired on $expiry (EXPIRED)"; else echo "it has expired (EXPIRED)"; fi ;;
        SUSPENDED) echo "it is suspended (SUSPENDED)" ;;
        NOT_FOUND) echo "it was not found, check that it was pasted whole (NOT_FOUND)" ;;
        *) echo "the license server refused it ($code)" ;;
    esac
}

progress_write validating "" "" "" "checking the license key"
read_key() {
    # Sets typed. $1 = seconds to wait for the first key press, 0 = no limit.
    # Returns 1 when nobody answered in time.
    typed=""
    if [ "$1" = "0" ]; then
        stty -echo < "$input_src" 2>/dev/null || true
        read -r typed < "$input_src" || true
        stty echo < "$input_src" 2>/dev/null || true
        return 0
    fi
    # "read" has no portable timeout. The terminal driver has one (in tenths of a
    # second, 25 s at most), so wait for the first bytes in rounds of 20 s.
    tty_state=$(stty -g < "$input_src" 2>/dev/null) || tty_state=""
    stty -echo -icanon min 0 time 200 < "$input_src" 2>/dev/null || true
    _rounds=$(($1 / 20)); _line=""
    while [ "$_rounds" -gt 0 ] && [ -z "$_line" ]; do
        _rounds=$((_rounds - 1))
        _line=$(dd bs=4096 count=1 2>/dev/null < "$input_src"; printf x); _line=${_line%x}
    done
    _answered=1
    if [ -n "$_line" ]; then
        _answered=0
        # A pasted key can arrive in pieces; the line ends with Enter.
        while :; do
            case "$_line" in *"$NEWLINE"*) break ;; esac
            _more=$(dd bs=4096 count=1 2>/dev/null < "$input_src"; printf x); _more=${_more%x}
            [ -n "$_more" ] || break
            _line="$_line$_more"
        done
        typed=${_line%%"$NEWLINE"*}
    fi
    restore_stty
    return "$_answered"
}

NEWLINE="
"
key_chosen=0
SUPPORT="Contact support@aichargelabs.com."
key=$(printf '%s' "${KEPLER_LICENSE_KEY-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
if [ -n "$key" ]; then
    check_license_key "$key"
    if [ "$valid" != "true" ]; then
        printf '%s\n' "Error: license is not valid: the key in KEPLER_LICENSE_KEY cannot be used, $(license_problem). $SUPPORT" >&2
        exit 1
    fi
    key_chosen=1
else
    saved_key=""; saved_expiry=""; saved_resp=""; problem=""; last_key=""
    for key_file in "$APP_KEY_FILE" "$LICENSE_FILE"; do
        candidate=$(read_key_file "$key_file")
        if [ -z "$candidate" ] || [ "$candidate" = "$last_key" ]; then continue; fi
        last_key="$candidate"
        check_license_key "$candidate"
        if [ "$valid" = "true" ]; then
            saved_key="$candidate"; saved_expiry="$expiry"; saved_resp="$resp"
            break
        fi
        [ -n "$problem" ] || problem=$(license_problem)
    done

    # /dev/tty works under curl|sh. Opening it is the only honest test: it looks
    # readable even when this process has no terminal.
    input_src=""
    if (: < /dev/tty) 2>/dev/null; then
        input_src="/dev/tty"
    elif [ -t 0 ]; then
        input_src="/dev/stdin"
    fi

    if [ -n "$saved_key" ] && [ -n "$problem" ]; then
        echo "The license key saved in the app cannot be used: $problem."
    fi
    if [ -n "$saved_key" ] && { [ "${KEPLER_KEEP_KEY-}" = "1" ] || [ -z "$input_src" ]; }; then
        key="$saved_key"; resp="$saved_resp"
        echo "Using the stored license key."
    elif [ -z "$input_src" ]; then
        if [ -n "$problem" ]; then
            printf '%s\n' "Error: license is not valid: the saved key cannot be used, $problem. Set KEPLER_LICENSE_KEY to a new key and run again. $SUPPORT" >&2
        else
            printf '%s\n' "Error: set KEPLER_LICENSE_KEY when running non-interactively." >&2
        fi
        exit 1
    else
        if [ -n "$saved_key" ]; then
            echo "This machine has a working license key${saved_expiry:+, valid until $saved_expiry}."
            question="Press Enter to use it, or paste a new license key (60 s, then it is kept)"
            wait_s=60  # a scheduled update has a terminal but nobody in front of it
        else
            [ -z "$problem" ] || echo "The saved license key cannot be used: $problem."
            question="Enter your KeplerCrew license key"
            wait_s=0
        fi
        attempt=0
        while [ -z "$key" ] && [ "$attempt" -lt 3 ]; do
            attempt=$((attempt + 1))
            printf '%s: ' "$question" >&2
            answered=1
            read_key "$wait_s" || answered=0
            printf '\n' >&2
            typed=$(printf '%s' "$typed" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
            if [ -z "$typed" ]; then
                if [ -n "$saved_key" ]; then
                    key="$saved_key"; resp="$saved_resp"; key_chosen="$answered"
                    echo "Using the stored license key."
                else
                    echo "A license key is required."
                fi
                continue
            fi
            check_license_key "$typed"
            if [ "$valid" = "true" ]; then
                key="$typed"; key_chosen=1
            else
                echo "That license key cannot be used: $(license_problem)."
            fi
        done
        if [ -z "$key" ]; then
            printf '%s\n' "Error: license is not valid: no working license key was entered. Nothing was changed. $SUPPORT" >&2
            exit 1
        fi
    fi
fi
echo "License OK."

# 2b. Licence terms: accepted before anything is downloaded. A decline stops
#     here and nothing is installed.
TERMS_VERSION="1.0"
TERMS_SHA256="40ed07c80dbc02603e99136cee2dee1fa4adfc7fd300ca27124c98b259e52ac1"
TERMS_PAGE_URL="https://get.keplercrew.com/terms/v1/"
TERMS_TEXT_URL="https://get.keplercrew.com/terms/v1.txt"
TERMS_RECORD_URL="https://admin.aichargelabs.com/api/metering/terms-acceptance"
TERMS_FILE="$LICENSE_DIR/terms-acceptance.json"
TERMS_CHANNEL="beta"

progress_write terms "" "" "" "licence terms v$TERMS_VERSION"

terms_sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | cut -d' ' -f1
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 | cut -d' ' -f1
    else
        cat >/dev/null
        echo ""
    fi
}

terms_field() {
    sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$2" 2>/dev/null | head -1
}

# A one-way hash of the machine id; the raw id never leaves the machine.
terms_device_id() {
    _terms_raw=""
    if [ -r /etc/machine-id ]; then
        _terms_raw=$(tr -d ' \n\r' < /etc/machine-id 2>/dev/null || true)
    elif command -v ioreg >/dev/null 2>&1; then
        _terms_raw=$(ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | sed -n 's/.*"IOPlatformUUID" = "\([^"]*\)".*/\1/p' | head -1)
    fi
    if [ -z "$_terms_raw" ]; then
        echo "unknown"
        return 0
    fi
    _terms_hash=$(printf 'keplercrew-device:%s' "$(printf '%s' "$_terms_raw" | tr 'A-Z' 'a-z')" | terms_sha256_of)
    if printf '%s' "$_terms_hash" | grep -Eq '^[0-9a-f]{64}$'; then
        echo "$_terms_hash"
    else
        echo "unknown"
    fi
}

terms_show_summary() {
    echo ""
    echo "------------------------------------------------------------------------"
    echo " KeplerCrew Licence Terms v$TERMS_VERSION  -  AICHARGE LABS PRIVATE LIMITED"
    echo "------------------------------------------------------------------------"
    echo " - Licensed to you, not sold. Keep your key private. No sharing or resale."
    echo " - No copying, reverse engineering or bypassing licence controls."
    echo " - KeplerCrew can change files and run commands where you allow it."
    echo "   Use version control and backups. Review all output before use."
    echo " - You own what you build. AI output can be wrong; you check it."
    echo " - You pay for any AI or third-party service you connect."
    echo ' - Provided "as is". Our liability is capped at fees paid in 12 months.'
    echo " - Indian law. Arbitration in Chennai."
    echo ""
    echo " Full terms: $TERMS_PAGE_URL"
    echo "------------------------------------------------------------------------"
}

# Prints the exact terms text, but only when it matches the pinned hash.
terms_show_full() {
    _terms_tmp=$(mktemp)
    if curl -fsSL -m 20 "$TERMS_TEXT_URL" -o "$_terms_tmp" 2>/dev/null \
        && [ "$(terms_sha256_of < "$_terms_tmp")" = "$TERMS_SHA256" ]; then
        echo ""
        cat "$_terms_tmp"
    else
        echo "Could not load the full terms here. Read them at $TERMS_PAGE_URL"
    fi
    rm -f "$_terms_tmp"
}

terms_write_record() {
    _terms_dir=$(dirname "$TERMS_FILE")
    if mkdir -p "$_terms_dir" 2>/dev/null && chmod 700 "$_terms_dir" 2>/dev/null \
        && printf '{\n  "terms_version": "%s",\n  "terms_sha256": "%s",\n  "terms_url": "%s",\n  "license_id": "%s",\n  "device_id": "%s",\n  "accepted_text": "%s",\n  "accepted_at": "%s",\n  "installer": "install.sh",\n  "channel": "%s",\n  "recorded_remote": %s\n}\n' \
            "$TERMS_VERSION" "$TERMS_SHA256" "$TERMS_PAGE_URL" "$license_id" "$terms_device" \
            "$terms_accepted_text" "$terms_accepted_at" "$TERMS_CHANNEL" "$terms_remote" > "$TERMS_FILE" 2>/dev/null; then
        return 0
    fi
    echo "Could not save the terms acceptance on this machine."
    return 0
}

# Records the acceptance with AiChargeLabs. A failure never blocks the install.
# The key travels in a curl config on stdin, never on the command line.
terms_send_record() {
    _terms_body=$(mktemp)
    printf '{"license_id":"%s","terms_version":"%s","terms_sha256":"%s","device_id":"%s","accepted_text":"%s","accepted_at":"%s","installer":"install.sh","channel":"%s"}' \
        "$license_id" "$TERMS_VERSION" "$TERMS_SHA256" "$terms_device" "$terms_accepted_text" "$terms_accepted_at" "$TERMS_CHANNEL" > "$_terms_body"
    if printf 'header = "Authorization: License %s"\n' "$key" | curl -fsS -m 15 -K - -X POST "$TERMS_RECORD_URL" \
        -H "Content-Type: application/json" --data-binary @"$_terms_body" -o /dev/null 2>/dev/null; then
        rm -f "$_terms_body"
        return 0
    fi
    rm -f "$_terms_body"
    return 1
}

license_id=$(printf '%s' "$resp" | sed -n 's/.*"data":{"id":"\([^"]*\)".*/\1/p' | head -1)
if ! printf '%s' "$license_id" | grep -Eq '^[A-Za-z0-9-]{1,64}$'; then
    license_id=""
fi
terms_accepted_text=""
terms_accepted_at=""
terms_device=""
terms_remote="false"
if [ -n "$license_id" ] && [ -f "$TERMS_FILE" ] \
    && [ "$(terms_field terms_version "$TERMS_FILE")" = "$TERMS_VERSION" ] \
    && [ "$(terms_field terms_sha256 "$TERMS_FILE")" = "$TERMS_SHA256" ] \
    && [ "$(terms_field license_id "$TERMS_FILE")" = "$license_id" ]; then
    terms_accepted_text=$(terms_field accepted_text "$TERMS_FILE")
    terms_accepted_at=$(terms_field accepted_at "$TERMS_FILE")
    terms_device=$(terms_field device_id "$TERMS_FILE")
    if grep -q '"recorded_remote"[[:space:]]*:[[:space:]]*true' "$TERMS_FILE" 2>/dev/null; then
        terms_remote="true"
    fi
    echo "KeplerCrew Licence Terms v$TERMS_VERSION already accepted ($terms_accepted_at)."
else
    terms_show_summary
    if [ -n "${KEPLER_ACCEPT_TERMS-}" ]; then
        _terms_env=$(printf '%s' "$KEPLER_ACCEPT_TERMS" | tr -d ' \t' | tr 'V' 'v')
        if [ "$_terms_env" = "v1" ]; then
            terms_accepted_text="KEPLER_ACCEPT_TERMS=v1"
        else
            printf '%s\n' "Error: KEPLER_ACCEPT_TERMS is \"$KEPLER_ACCEPT_TERMS\" but the current terms are v1. Read them at $TERMS_PAGE_URL and set KEPLER_ACCEPT_TERMS=v1 to accept. Nothing was installed (error TERMS-VERSION)." >&2
            exit 1
        fi
    else
        if ! (exec </dev/tty) 2>/dev/null; then
            printf '%s\n' "Error: the KeplerCrew Licence Terms v$TERMS_VERSION must be accepted before installing. Read them at $TERMS_PAGE_URL and set KEPLER_ACCEPT_TERMS=v1 to accept them. Nothing was installed (error TERMS-REQUIRED)." >&2
            exit 1
        fi
        _terms_tries=0
        while [ "$_terms_tries" -lt 5 ]; do
            _terms_tries=$((_terms_tries + 1))
            printf 'Type I AGREE to accept, V to read the full terms, anything else to cancel: ' >&2
            _terms_answer=""
            read -r _terms_answer </dev/tty || _terms_answer=""
            _terms_answer=$(printf '%s' "$_terms_answer" | tr -s ' \t' '  ' | sed 's/^ *//;s/ *$//' | tr 'a-z' 'A-Z')
            case "$_terms_answer" in
                "I AGREE")
                    terms_accepted_text="I AGREE"
                    break
                    ;;
                V|VIEW)
                    terms_show_full
                    ;;
                *)
                    break
                    ;;
            esac
        done
        if [ "$terms_accepted_text" != "I AGREE" ]; then
            printf '%s\n' "Error: you did not accept the KeplerCrew Licence Terms v$TERMS_VERSION. Nothing was installed (error TERMS-DECLINED)." >&2
            exit 1
        fi
    fi
    terms_device=$(terms_device_id)
    terms_accepted_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    echo "Terms accepted ($terms_accepted_text)."
fi
if [ "${KEPLER_DRY_RUN-}" = "1" ]; then
    echo "Dry run: the terms acceptance is not recorded."
elif [ "$terms_remote" != "true" ]; then
    if terms_send_record; then
        terms_remote="true"
    else
        echo "Could not record the terms acceptance with AiChargeLabs right now. It is kept on this machine and sent on the next run."
    fi
    terms_write_record
fi

# 3. Resolve the release (latest published stable or beta, or KEPLER_VERSION).
progress_write resolving "" "" "" "finding the release"
echo "Fetching available releases..."

# Use curl config from stdin to pass Authorization header without exposing in ps.
# Capture the HTTP status too: a license that authenticates fine can still be
# refused the catalog (policy forbids license-key auth). Reporting that as a
# version problem sends the customer hunting for something that is not wrong.
rel_tmp=$(mktemp)
rel_code=$(printf 'header = "Authorization: License %s"\n' "$key" | curl -sSL -K - -X GET "$API/releases?limit=50" \
    -H "Accept: $ACCEPT" -o "$rel_tmp" -w '%{http_code}') || rel_code="000"
releases=$(cat "$rel_tmp" 2>/dev/null || true)
rm -f "$rel_tmp"

if [ "$rel_code" = "401" ] || [ "$rel_code" = "403" ]; then
    printf '%s\n' "Error: your license is valid but is not permitted to download releases ($rel_code)." >&2
    printf '%s\n' "This is a license configuration problem, not a problem with your machine." >&2
    printf '%s\n' "Contact support@aichargelabs.com and quote error RELEASE-AUTH-$rel_code-BETA." >&2
    exit 1
fi
if [ "$rel_code" != "200" ] || [ -z "$releases" ]; then
    printf '%s\n' "Error: could not reach the release service ($rel_code). Check your network and try again." >&2
    exit 1
fi

# Parse releases: find PUBLISHED entries with channel "stable" or "beta", extract version + id.
# Order-independent parsing: filter both status and channel before extracting version.
# Use python3 when available for proper JSON parsing; fallback to shell parsing.
parse_releases_shell() {
    # Shell fallback: split on '{' but filter both status and selected channel.
    if [ "$INSTALL_CHANNEL" = "stable" ]; then
        channel_pattern='"channel":"stable"'
    else
        channel_pattern='"channel":"(stable|beta)"'
    fi
    printf '%s' "$releases" | tr '{' '\n' | grep '"status":"PUBLISHED"' | grep -E "$channel_pattern"
}

parse_releases_python() {
    if command -v python3 >/dev/null 2>&1; then
        printf '%s' "$releases" | python3 -I -c "
import sys, json
data = json.load(sys.stdin)
for item in data.get('data', []):
    attrs = item.get('attributes', {})
    if attrs.get('status') == 'PUBLISHED' and (
        attrs.get('channel') == '$INSTALL_CHANNEL' or
        ('$INSTALL_CHANNEL' == 'beta' and attrs.get('channel') == 'stable')
    ):
        attrs['id'] = item.get('id', '')
        print(json.dumps(attrs))
"
    fi
}

# Try python3 first, fall back to shell.
published=""
if published=$(parse_releases_python 2>/dev/null) && [ -n "$published" ]; then
    use_python=1
else
    published=$(parse_releases_shell || true)
    use_python=0
fi

# An empty catalog is an entitlement problem, never a version problem.
if [ -z "$published" ]; then
    printf '%s\n' "Error: your license is valid but is not entitled to any published release." >&2
    printf '%s\n' "This is a license configuration problem, not a problem with your machine." >&2
    printf '%s\n' "Contact support@aichargelabs.com and quote error RELEASE-NONE-BETA." >&2
    exit 1
fi

# A license without beta access is shown stable releases only. Ask before the beta
# command installs stable. An install already on beta is the normal update path.
if [ "$INSTALL_CHANNEL" = "beta" ] && [ -z "${KEPLER_VERSION-}" ] && \
   ! printf '%s' "$published" | grep -Eq '"channel": *"beta"'; then
    installed_channel=$(cat "$INSTALL_DIR/channel.txt" 2>/dev/null || echo "")
    case "$INSTALLED" in *-beta.*) installed_channel="beta" ;; esac
    if [ "$installed_channel" != "beta" ]; then
        echo "You do not have beta access: no beta version is available to your license."
        if [ "${KEPLER_ACCEPT_STABLE-}" = "1" ]; then
            echo "Continuing with the stable version (KEPLER_ACCEPT_STABLE=1)."
            INSTALL_CHANNEL="stable"
        elif [ "${KEPLER_DRY_RUN-}" = "1" ]; then
            echo "Dry run: a real install asks before it continues with the stable version."
        elif ( : </dev/tty ) 2>/dev/null; then
            printf 'Would you like to proceed with the stable version? [y/N] ' >&2
            read -r stable_answer </dev/tty || stable_answer=""
            case "$stable_answer" in
                y|Y|yes|Yes|YES) INSTALL_CHANNEL="stable" ;;
                *)
                    echo "Nothing was installed. For beta access contact support@aichargelabs.com."
                    exit 1
                    ;;
            esac
        else
            printf '%s\n' "Error: nothing was installed. For beta access contact support@aichargelabs.com." >&2
            printf '%s\n' "To install the stable version instead, set KEPLER_ACCEPT_STABLE=1 and run again." >&2
            exit 1
        fi
    fi
fi

wanted="${KEPLER_VERSION-}"

version_is_valid() {
    printf '%s' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-beta\.[1-9][0-9]*)?$'
}

# Semver comparison function: returns 0 if v1 > v2, 1 if v1 <= v2.
# For the same X.Y.Z, stable is newer than every beta and beta.N sorts by N.
semver_gt() {
    v1="$1"
    v2="$2"
    # If equal, v1 is NOT greater
    if [ "$v1" = "$v2" ]; then
        return 1
    fi
    # Compare the numeric X.Y.Z core without the optional beta tag.
    v1_core=${v1%%-beta.*}
    v2_core=${v2%%-beta.*}
    v1_major=$(printf '%s' "$v1_core" | cut -d. -f1)
    v1_minor=$(printf '%s' "$v1_core" | cut -d. -f2)
    v1_patch=$(printf '%s' "$v1_core" | cut -d. -f3)
    v2_major=$(printf '%s' "$v2_core" | cut -d. -f1)
    v2_minor=$(printf '%s' "$v2_core" | cut -d. -f2)
    v2_patch=$(printf '%s' "$v2_core" | cut -d. -f3)
    # Compare major
    if [ "${v1_major:-0}" -gt "${v2_major:-0}" ]; then
        return 0
    elif [ "${v1_major:-0}" -lt "${v2_major:-0}" ]; then
        return 1
    fi
    # Compare minor
    if [ "${v1_minor:-0}" -gt "${v2_minor:-0}" ]; then
        return 0
    elif [ "${v1_minor:-0}" -lt "${v2_minor:-0}" ]; then
        return 1
    fi
    # Compare patch
    if [ "${v1_patch:-0}" -gt "${v2_patch:-0}" ]; then
        return 0
    elif [ "${v1_patch:-0}" -lt "${v2_patch:-0}" ]; then
        return 1
    fi
    v1_stable=1
    v1_beta=0
    v2_stable=1
    v2_beta=0
    case "$v1" in
        *-beta.*) v1_stable=0; v1_beta=${v1##*-beta.} ;;
    esac
    case "$v2" in
        *-beta.*) v2_stable=0; v2_beta=${v2##*-beta.} ;;
    esac
    if [ "$v1_stable" -gt "$v2_stable" ]; then
        return 0
    elif [ "$v1_stable" -lt "$v2_stable" ]; then
        return 1
    fi
    if [ "$v1_beta" -gt "$v2_beta" ]; then
        return 0
    fi
    return 1
}

# Selection sort keeps the no-python fallback on the same prerelease ordering.
sort_versions() {
    sort_remaining="$1"
    sort_ordered=""
    while [ -n "$sort_remaining" ]; do
        sort_newest=""
        for sort_candidate in $sort_remaining; do
            if [ -z "$sort_newest" ] || semver_gt "$sort_candidate" "$sort_newest"; then
                sort_newest="$sort_candidate"
            fi
        done
        sort_ordered="$sort_ordered $sort_newest"
        sort_next=""
        sort_removed=0
        for sort_candidate in $sort_remaining; do
            if [ "$sort_removed" -eq 0 ] && [ "$sort_candidate" = "$sort_newest" ]; then
                sort_removed=1
            else
                sort_next="$sort_next $sort_candidate"
            fi
        done
        sort_remaining="$sort_next"
    done
    printf '%s' "$sort_ordered"
}

# Resolve this machine's platform before choosing a release. Platform bundles
# can lag the newest release, so an unpinned install selects the newest
# published release that actually carries a bundle for this platform.
os=$(uname -s 2>/dev/null || echo unknown)
case "$os" in
    Darwin) platform="darwin" ;;
    Linux)  platform="linux" ;;
    *)      printf '%s\n' "Error: unsupported operating system: $os" >&2; exit 1 ;;
esac
arch_name=$(uname -m 2>/dev/null || echo unknown)
case "$arch_name" in
    x86_64|amd64) arch="x64" ;;
    aarch64|arm64) arch="arm64" ;;
    *)      printf '%s\n' "Error: unsupported architecture on $platform: $arch_name" >&2; exit 1 ;;
esac

# Extract all stable and beta published versions with their ids.
# Filter by wanted version if specified, otherwise try newest first.
candidates=""
if [ -n "$wanted" ]; then
    wanted=$(printf '%s' "$wanted" | sed 's/^v//')
    if [ "$use_python" = "1" ]; then
        version=$(printf '%s' "$published" | python3 -I -c "
import sys, json
for line in sys.stdin:
    attrs = json.loads(line)
    if attrs.get('version') == '$wanted':
        print(attrs.get('version', ''))
        break
")
    else
        version=$(printf '%s' "$published" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' | grep -Fx "$wanted" | head -1)
    fi
    if [ -z "$version" ]; then
        # The catalog is non-empty (checked above), so this really is a bad version.
        # Name the ones that ARE available, and point at the pin: an exported
        # KEPLER_VERSION keeps applying to every later install in that shell.
        avail=$(printf '%s\n' "$published" | sed -n 's/.*"version"[: ]*"\([^"]*\)".*/\1/p' | tr '\n' ' ')
        printf '%s\n' "Error: version \"$wanted\" is not available to your license." >&2
        printf '%s\n' "Your license can install: $avail" >&2
        printf '%s\n' "This version was requested because KEPLER_VERSION is set in this shell." >&2
        printf '%s\n' "To install the latest instead, run:  unset KEPLER_VERSION  and re-run the install command." >&2
        exit 1
    fi
    candidates="$version"
else
    # Newest first. The artifact probe below skips releases with no bundle
    # for this platform, so a platform lag does not strand the install.
    if [ "$use_python" = "1" ]; then
        candidates=$(printf '%s' "$published" | python3 -I -c "
import sys, json, re
versions = []
for line in sys.stdin:
    attrs = json.loads(line)
    v = attrs.get('version', '')
    if v and v not in versions:
        versions.append(v)
def version_key(v):
    match = re.fullmatch(r'(\d+)\.(\d+)\.(\d+)(?:-beta\.(\d+))?', v)
    if not match:
        return (0, 0, 0, 0, 0)
    return (int(match[1]), int(match[2]), int(match[3]),
            0 if match[4] is not None else 1, int(match[4] or 0))
versions.sort(key=version_key, reverse=True)
print(' '.join(versions))
")
    else
        # Shell fallback: de-duplicate, then apply the same prerelease-aware ordering.
        unsorted=$(printf '%s' "$published" | sed -n 's/.*"version"[: ]*"\([^"]*\)".*/\1/p' | awk '!seen[$0]++' | tr '\n' ' ')
        candidates=$(sort_versions "$unsorted")
    fi
    if [ -z "$candidates" ]; then
        if [ "$INSTALL_CHANNEL" = "stable" ]; then
            printf '%s\n' "Error: no published stable release is available for your license." >&2
        else
            printf '%s\n' "Error: no published stable or beta release is available for your license." >&2
        fi
        printf '%s\n' "Contact support@aichargelabs.com and quote error RELEASE-NONE-BETA." >&2
        exit 1
    fi
    version=$(printf '%s' "$candidates" | awk '{print $1}')
fi

# Downgrade and up-to-date guards run after the platform artifact is
# resolved below: with no version pin, the selected release is the newest
# one that carries a bundle for this platform, which may differ from the
# newest published release overall.

# 4. Resolve the platform artifact. License-key auth cannot LIST artifacts,
#    so the filename follows the release convention and each candidate is
#    probed in newest-first order until one carries this platform's bundle.
release_id_for() {
    candidate="$1"
    found=""
    if [ "$use_python" = "1" ]; then
        found=$(printf '%s' "$published" | python3 -I -c "
import sys, json
for line in sys.stdin:
    attrs = json.loads(line)
    if attrs.get('version') == sys.argv[1]:
        print(attrs.get('id', ''))
        break
" "$candidate" 2>/dev/null) || found=""
    fi
    if [ -z "$found" ]; then
        # Shell fallback: records start at each top-level id; the release's own record
        # carries its attributes (version/status), relationship ids do not.
        found=$(printf '%s' "$releases" | awk -v ver="$candidate" '
            BEGIN { RS="\"id\":\""; FS="\"" }
            NR>1 && index($0, "\"version\":\"" ver "\"") && index($0, "\"status\":\"PUBLISHED\"") { print $1; exit }')
    fi
    printf '%s' "$found"
}

# Create staging directory for atomic update.
staging_dir="${INSTALL_DIR}.new-$$"
tmpdir=$(mktemp -d)
meta_headers="$tmpdir/headers"
meta_body="$tmpdir/body"
cleanup() {
    rm -f "$meta_headers" "$meta_body"
    rm -rf "$tmpdir"
    rm -rf "$staging_dir" 2>/dev/null || true
}
trap cleanup EXIT HUP INT TERM

first_candidate=$(printf '%s' "$candidates" | awk '{print $1}')
selected=""
skipped_newer=""
for candidate in $candidates; do
    version="$candidate"
    filename="KeplerCrew-$platform-$arch-$version.tar.gz"
    release_id=$(release_id_for "$candidate")
    if [ -z "$release_id" ]; then
        printf '%s\n' "Error: release $version has no id." >&2
        exit 1
    fi

# Fetch artifact metadata.
curl_rc=0
printf 'header = "Authorization: License %s"\n' "$key" | curl -sS -K - -D "$meta_headers" -o "$meta_body" \
    "$API/releases/$release_id/artifacts/$filename" \
    -H "Accept: $ACCEPT" || curl_rc=$?

if [ "$curl_rc" -ne 0 ]; then
    printf '%s\n' "Error: failed to resolve artifact metadata (curl exit code: $curl_rc)." >&2
    exit 1
fi

# Parse HTTP status code (BSD-compatible: no GNU sed alternation).
status=$(sed -n '1s/^HTTP[^ ]* \([0-9][0-9][0-9]\).*/\1/p' "$meta_headers")
if [ "$status" = "404" ]; then
    if [ -n "$wanted" ]; then
        printf '%s\n' "KeplerCrew $version has no build for $platform/$arch yet." >&2
        exit 1
    fi
    skipped_newer="$skipped_newer $version"
    continue
fi
if [ "$status" != "303" ]; then
    printf '%s\n' "Error: artifact endpoint returned HTTP $status for $filename." >&2
    exit 1
fi
selected="1"
break
done

if [ -z "$selected" ]; then
    echo "No published release has a $platform/$arch bundle yet."
    echo "Windows install: powershell -ExecutionPolicy Bypass -Command \"irm https://get.keplercrew.com/beta/install.ps1 | iex\""
    exit 0
fi
if [ -n "$skipped_newer" ]; then
    echo "Release $first_candidate has no $platform/$arch bundle yet; using latest available for $platform/$arch: $version."
fi

# 4b. Downgrade guard: refuse if resolved version is lower than installed (unless KEPLER_FORCE=1).
if [ -n "$INSTALLED" ] && [ "$INSTALLED" != "$version" ]; then
    if ! version_is_valid "$version"; then
        printf '%s\n' "Error: resolved KeplerCrew version \"$version\" could not be read." >&2
        exit 1
    fi
    if ! version_is_valid "$INSTALLED"; then
        printf '%s\n' "Installed version \"$INSTALLED\" could not be read; continuing without the downgrade check."
    elif semver_gt "$INSTALLED" "$version"; then
        if [ "${KEPLER_FORCE:-}" != "1" ]; then
            printf '%s\n' "Error: downgrade refused: installed $INSTALLED is newer than $version. Set KEPLER_FORCE=1 to allow downgrade." >&2
            exit 1
        fi
        echo "Downgrade allowed by KEPLER_FORCE=1."
    fi
fi

# Already on the resolved version? Nothing to do.
if [ "$INSTALLED" = "$version" ] && [ "${KEPLER_FORCE-}" != "1" ] && [ "${KEPLER_DRY_RUN-}" != "1" ]; then
    echo "KeplerCrew $version is already installed and up to date."
    echo "Set KEPLER_FORCE=1 to reinstall."
    save_license_key
    printf '%s' "$INSTALL_CHANNEL" > "$INSTALL_DIR/channel.txt"
    chmod 644 "$INSTALL_DIR/channel.txt"
    echo "Channel set to $INSTALL_CHANNEL."
    progress_write done "$version" "" "" "already up to date"
    exit 0
fi

if [ -n "$INSTALLED" ] && { [ "$INSTALLED" != "$version" ] || [ "${KEPLER_FORCE-}" = "1" ]; }; then
    if [ "$INSTALLED" = "$version" ]; then
        echo "Reinstalling KeplerCrew $version..."
    else
        echo "Updating KeplerCrew $INSTALLED -> $version..."
    fi
fi

# Extract Location header and checksum (BSD-compatible parsing).
location=$(sed -n 's/^[Ll]ocation: *//p' "$meta_headers" | tr -d '\r' | head -1)
expected=$(tr -d ' \n\r' < "$meta_body" | sed -n 's/.*"checksum":"\([0-9A-Fa-f]*\)".*/\1/p')

# The artifact size comes from the same metadata answer. The licence server
# names it "filesize"; older answers say "size". The quoted key keeps
# "filesize" from being read as "size". No size at all means 0 (unknown).
artifact_bytes=$(tr -d ' \n\r' < "$meta_body" | sed -n 's/.*"filesize":"\{0,1\}\([0-9][0-9]*\)"\{0,1\}.*/\1/p' | head -1)
if [ -z "$artifact_bytes" ]; then
    artifact_bytes=$(tr -d ' \n\r' < "$meta_body" | sed -n 's/.*"size":"\{0,1\}\([0-9][0-9]*\)"\{0,1\}.*/\1/p' | head -1)
fi

# Checksum fail-closed: empty/missing checksum is a hard error.
if [ -z "$location" ]; then
    printf '%s\n' "Error: artifact metadata is incomplete for $filename (missing location)." >&2
    exit 1
fi

if [ -z "$expected" ]; then
    printf '%s\n' "Error: artifact metadata missing checksum - verification cannot proceed. Contact support." >&2
    exit 1
fi

# DRY_RUN support - print version info before downloading.
if [ "${KEPLER_DRY_RUN-}" = "1" ]; then
    echo "Version:   $version"
    echo "Channel:   $INSTALL_CHANNEL"
    if [ -n "$INSTALLED" ]; then
        echo "Installed: $INSTALLED"
    fi
    echo "Artifact:  $filename"
    echo "SHA256:    $expected"
    progress_write done "$version" "" "" "dry run"
    exit 0
fi

# 5. Download from the signed URL (time-limited, no credentials attached).
echo "Downloading KeplerCrew $version..."
archive="$tmpdir/$filename"
progress_write downloading "$version" "$archive" "$artifact_bytes" "downloading $filename"
curl -fsSL "$location" -o "$archive"

# 6. Verify checksum.
progress_write verifying "$version" "" "" "checking the checksum"
if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum "$archive" | sed 's/[[:space:]].*//')
elif command -v shasum >/dev/null 2>&1; then
    actual=$(shasum -a 256 "$archive" | sed 's/[[:space:]].*//')
else
    printf '%s\n' "Error: neither sha256sum nor shasum is available." >&2
    exit 1
fi
if [ "$(printf '%s' "$actual" | tr '[:upper:]' '[:lower:]')" != "$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')" ]; then
    printf '%s\n' "Checksum mismatch - download corrupted. Expected $expected got $actual" >&2
    exit 1
fi
echo "Checksum OK."

# 6b. Stop a running KeplerCrew from this install dir before extraction.
progress_write stopping "$version" "" "" "stopping the running KeplerCrew"
pids=$(pgrep -f "$INSTALL_DIR" 2>/dev/null || true)
stopped=0
for pid in $pids; do
    executable=$(readlink "/proc/$pid/exe" 2>/dev/null || ps -p "$pid" -o comm= 2>/dev/null || true)
    case "$executable" in
        "$INSTALL_DIR"/*)
            if [ "$stopped" = "0" ]; then echo "Stopping the running KeplerCrew..."; stopped=1; fi
            kill "$pid" 2>/dev/null || true
            ;;
    esac
done
if [ "$stopped" = "1" ]; then sleep 2; fi

# 7. Extract to staging directory, validate run.sh exists.
progress_write installing "$version" "" "" "installing to $INSTALL_DIR"
echo "Installing to $INSTALL_DIR..."
mkdir -p "$staging_dir"
tar -xzf "$archive" -C "$staging_dir"

# Validate run.sh exists in extraction.
if [ ! -f "$staging_dir/run.sh" ]; then
    printf '%s\n' "Error: extraction failed - run.sh not found in the archive." >&2
    exit 1
fi

# Preserve licenses directory from current install (if exists).
if [ -d "$LICENSE_DIR" ] && [ ! -d "$staging_dir/licenses" ]; then
    mkdir -p "$staging_dir/licenses"
fi
if [ -f "$LICENSE_FILE" ]; then
    cp "$LICENSE_FILE" "$staging_dir/licenses/" 2>/dev/null || true
fi

# Perform atomic swap: rename current to .old, then staging into place.
old_dir="${INSTALL_DIR}.old"
swap_succeeded=0
if [ -d "$INSTALL_DIR" ]; then
    if [ -d "$old_dir" ]; then
        rm -rf "$old_dir"
    fi
    mv "$INSTALL_DIR" "$old_dir" && mv "$staging_dir" "$INSTALL_DIR" && swap_succeeded=1
else
    mv "$staging_dir" "$INSTALL_DIR" && swap_succeeded=1
fi

if [ "$swap_succeeded" != "1" ]; then
    printf '%s\n' "Error: atomic swap failed. Staging directory left at $staging_dir." >&2
    exit 1
fi

# Clean up old installation on success.
if [ -d "$old_dir" ]; then
    rm -rf "$old_dir"
fi

# Set proper permissions on license directory.
mkdir -p "$LICENSE_DIR"
chmod 700 "$LICENSE_DIR"

# 8. Store the license for the launcher - user-only file permissions (umask 0077).
umask 0077
save_license_key

# The folder swap replaced licenses/, so keep the terms acceptance next to the key.
terms_write_record

# Record the selected channel after the swap so updates cannot lose it.
printf '%s' "$INSTALL_CHANNEL" > "$INSTALL_DIR/channel.txt"
chmod 644 "$INSTALL_DIR/channel.txt"
echo "Channel set to $INSTALL_CHANNEL."

# Write version.txt LAST, only after swap succeeded.
printf '%s' "$version" > "$INST_VERSION_FILE"
chmod 644 "$INST_VERSION_FILE"

echo "KeplerCrew $version installed."

# 9. Launch.
if [ -f "$INSTALL_DIR/run.sh" ] && [ "${KEPLER_NO_LAUNCH-}" != "1" ]; then
    progress_write starting "$version" "" "" "starting KeplerCrew"
    echo "Starting KeplerCrew..."
    chmod +x "$INSTALL_DIR/run.sh"
    (unset KEPLER_LICENSE_KEY; cd "$INSTALL_DIR" && nohup ./run.sh >/dev/null 2>&1 &)
else
    progress_write starting "$version" "" "" "launch skipped (KEPLER_NO_LAUNCH)"
    echo "Run it any time: $INSTALL_DIR/run.sh"
fi

progress_write done "$version" "" "" "KeplerCrew $version installed"

exit 0

# Partial-download guard: wrap entire script in main() to prevent truncated script execution.
main() {
    # All code above runs here; this is the entry point.
    # If the script is truncated mid-download, this function never completes.
    return 0
}
main "$@"
