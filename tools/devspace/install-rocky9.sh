#!/usr/bin/env bash
# Rocky Linux 9, standalone DevSpace deployment. No device-specific credentials.
set -Eeuo pipefail
umask 022
trap 'echo "Installation failed at line $LINENO" >&2' ERR

DEVSPACE_VERSION=1.1.1
NODE_VERSION=24.21.0
BASE=/opt/devspace
RELEASE="$BASE/releases/$DEVSPACE_VERSION"
NODE_DIR="$BASE/node-v$NODE_VERSION"
SERVICE_USER=devspace
SERVICE_HOME=/home/devspace
WORKSPACE="$SERVICE_HOME/workspace"
UNIT=/etc/systemd/system/devspace.service
PUBLIC_URL=
USE_TUNNEL=0
TOKEN_FILE=
PAIR_URL=
CF_VERSION=2026.11.1
TUNNEL_UNIT=/etc/systemd/system/devspace-tunnel.service
TUNNEL_DIR=/etc/devspace-tunnel
TUNNEL_MARKER='# Managed by install-devspace-rocky9.sh (tunnel)'
CF_METRICS=127.0.0.1:20246
MARKER='# Managed by install-devspace-rocky9.sh'

usage() {
    echo "Usage: sudo bash install-rocky9.sh [--url https://mcp.example.com] [--tunnel] [--token-file /private/token | --pair-url https://pair.example.com/pair]"
    echo "  --tunnel     Install a named Cloudflare Tunnel; prompt for missing domain/token."
    echo "  --token-file Read the named tunnel token from a local file (implies --tunnel)."
    echo "  --pair-url   Redeem a one-time HTTPS enrollment code (implies --tunnel)."
    echo "  Without --tunnel, install DevSpace only."
    echo "Installs DevSpace $DEVSPACE_VERSION on Rocky Linux 9 with loopback port 7676."
}
while (( $# )); do
    case "$1" in
        --url)
            [[ $# -ge 2 ]] || { usage >&2; exit 2; }
            PUBLIC_URL="$2"; shift 2 ;;
        --tunnel) USE_TUNNEL=1; shift ;;
        --token-file)
            [[ $# -ge 2 ]] || { usage >&2; exit 2; }
            TOKEN_FILE="$2"; USE_TUNNEL=1; shift 2 ;;
        --pair-url)
            [[ $# -ge 2 ]] || { usage >&2; exit 2; }
            PAIR_URL="$2"; USE_TUNNEL=1; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
if [[ -n "$PUBLIC_URL" && ! "$PUBLIC_URL" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?/?$ ]]; then
    echo 'Use an HTTPS origin without a path, query, or credentials.' >&2
    exit 2
fi
if [[ -n "$PAIR_URL" ]]; then
    [[ -z "$TOKEN_FILE" && "$PAIR_URL" =~ ^https://[a-zA-Z0-9.-]+/pair$ && -n "$PUBLIC_URL" ]] || {
        echo 'Use --pair-url https://pair.example.com/pair with --url; do not combine with --token-file.' >&2
        exit 2
    }
fi
[[ $EUID -eq 0 ]] || { echo 'Run with sudo or as root.' >&2; exit 1; }
[[ -r /etc/os-release ]] || { echo 'Cannot identify OS.' >&2; exit 1; }
( . /etc/os-release; [[ "$ID" == rocky && "$VERSION_ID" =~ ^9(\.|$) ]] ) || {
    echo 'This installer is only for Rocky Linux 9.' >&2; exit 1;
}
case "$(uname -m)" in
    x86_64) ARCH=x64; EXPECTED=fd8e59d5a511510f6a298afb548f18c7d2b1be404d8b4a27d94fbe49f56cb2d6 ;;
    aarch64) ARCH=arm64; EXPECTED=6ad1325edbdb5649c379b75a237147a666c95d4f9ae8d340fef2d1575d289ad2 ;;
    *) echo 'Unsupported architecture.' >&2; exit 1 ;;
esac
command -v systemctl >/dev/null
command -v flock >/dev/null
exec 9>/run/lock/devspace-rocky9-install.lock
flock -n 9 || { echo "Another installer is running." >&2; exit 1; }
if [[ -L "$UNIT" ]]; then
    echo "Symlinked service unit: refusing to replace." >&2; exit 1
fi
if [[ -e "$UNIT" ]]; then
    grep -Fxq "$MARKER" "$UNIT" || {
        echo 'Existing unmanaged DevSpace service: refusing to overwrite.' >&2; exit 1;
    }
elif [[ "$(systemctl show -p LoadState --value devspace.service 2>/dev/null || true)" == loaded ]]; then
    echo 'Existing DevSpace service: refusing to overwrite.' >&2
    exit 1
fi
if ! systemctl is-active --quiet devspace.service && ss -H -ltn 'sport = :7676' 2>/dev/null | grep -q .; then
    echo 'Port 7676 is already occupied.' >&2; exit 1
fi


# Keep the public origin in sync with an existing managed connector.
if [[ -L "$TUNNEL_DIR" || -L "$TUNNEL_UNIT" ]]; then
    echo 'Symlinked tunnel configuration/service; refusing to modify.' >&2; exit 1
fi
for name in token origin pending-enrollment.json; do
    if [[ -L "$TUNNEL_DIR/$name" ]]; then echo 'Symlinked tunnel file; refusing to modify.' >&2; exit 1; fi
done
if [[ -f "$TUNNEL_DIR/origin" ]]; then
    IFS= read -r OLD_ORIGIN < "$TUNNEL_DIR/origin" || true
    if [[ -n "$PUBLIC_URL" && "${PUBLIC_URL%/}" != "$OLD_ORIGIN" ]]; then
        echo 'A different managed tunnel origin is already configured; refusing an implicit domain migration.' >&2; exit 1
    fi
    if (( USE_TUNNEL == 1 )) && [[ -z "$PUBLIC_URL" ]]; then PUBLIC_URL="$OLD_ORIGIN"; fi
fi
if (( USE_TUNNEL == 1 )); then
    if [[ -e "$TUNNEL_UNIT" ]] && ! grep -Fxq "$TUNNEL_MARKER" "$TUNNEL_UNIT"; then
        echo 'Existing unmanaged devspace-tunnel.service; refusing to overwrite.' >&2; exit 1
    fi
    if [[ ! -e "$TUNNEL_UNIT" && "$(systemctl show -p LoadState --value devspace-tunnel.service 2>/dev/null || true)" == loaded ]]; then
        echo 'Existing unmanaged devspace-tunnel.service; refusing to overwrite.' >&2; exit 1
    fi
    if [[ -z "$PUBLIC_URL" ]]; then
        if ! { IFS= read -r -p 'Cloudflare public hostname (e.g. mcp.example.com): ' PUBLIC_URL < /dev/tty; }; then
            echo 'Specify --url https://your-hostname for noninteractive installs.' >&2; exit 2
        fi
        if [[ "$PUBLIC_URL" != https://* ]]; then PUBLIC_URL="https://$PUBLIC_URL"; fi
    fi
    if [[ ! "$PUBLIC_URL" =~ ^https://[a-zA-Z0-9.-]+/?$ ]]; then
        echo 'Named tunnel requires an HTTPS hostname without a port or path.' >&2; exit 2
    fi
    PUBLIC_URL="${PUBLIC_URL%/}"
    set +x
    umask 077
    CF_TOKEN=
    if [[ -n "$TOKEN_FILE" ]]; then
        [[ -f "$TOKEN_FILE" && -r "$TOKEN_FILE" ]] || { echo 'Token file not readable.' >&2; exit 2; }
        IFS= read -r CF_TOKEN < "$TOKEN_FILE" || true
    elif [[ -f "$TUNNEL_DIR/token" ]]; then
        IFS= read -r CF_TOKEN < "$TUNNEL_DIR/token" || true
    elif [[ -n "$PAIR_URL" || -f "$TUNNEL_DIR/pending-enrollment.json" ]]; then
        # Persist only the restricted connector credential, not the CF management key or pairing code.
        command -v curl >/dev/null && command -v python3 >/dev/null || {
            echo 'Install curl and python3 before pairing.' >&2; exit 2
        }
        install -d -o root -g root -m 0700 "$TUNNEL_DIR"
        pending="$TUNNEL_DIR/pending-enrollment.json"
        parse_enrollment() {
            python3 -c 'import json,sys,re
d=json.load(open(sys.argv[1],encoding="utf-8"))
t=d.get("token")
if d.get("public_url")!=sys.argv[2] or not isinstance(t,str) or not re.fullmatch(r"[A-Za-z0-9_+/=-]{40,4096}",t):
    raise SystemExit("Enrollment profile does not match target hostname")
sys.stdout.write(t)' "$1" "$PUBLIC_URL"
        }
        if [[ ! -f "$pending" ]]; then
            [[ -n "$PAIR_URL" ]] || { echo 'Missing enrollment URL.' >&2; exit 2; }
            if ! { IFS= read -r -s -p 'One-time deployment pairing code: ' PAIR_CODE < /dev/tty; }; then
                echo 'Interactive terminal required for one-time pairing.' >&2; exit 2
            fi
            printf '\n'
            if [[ ! "$PAIR_CODE" =~ ^[A-Za-z0-9_-]{43}$ ]]; then
                unset PAIR_CODE; echo 'Invalid pairing code format.' >&2; exit 2
            fi
            pending_tmp="$(mktemp "$TUNNEL_DIR/.enrollment.XXXXXX")"
            if ! printf 'X-DevSpace-Pair: %s\n' "$PAIR_CODE" | curl -fsS --proto '=https' --connect-timeout 10 --max-time 25 \
                --request POST --header @- "$PAIR_URL" -o "$pending_tmp"; then
                unset PAIR_CODE; rm -f -- "$pending_tmp"
                echo 'Pairing failed or expired. Request a new deployment code.' >&2; exit 1
            fi
            unset PAIR_CODE
            if ! CF_TOKEN="$(parse_enrollment "$pending_tmp")"; then rm -f -- "$pending_tmp"; exit 1; fi
            mv -T "$pending_tmp" "$pending"
            chmod 0600 "$pending"
            echo 'Secure enrollment profile received; no Cloudflare token input needed.'
        else
            CF_TOKEN="$(parse_enrollment "$pending")"
            echo 'Reusing pending enrollment profile from previous installation.'
        fi
    else
        printf '%s\n' 'Create a named Tunnel in Cloudflare Zero Trust; route the hostname to http://127.0.0.1:7676.'
        if ! { IFS= read -r -s -p 'Paste Cloudflare Tunnel token (hidden): ' CF_TOKEN < /dev/tty; }; then
            echo 'Supply --token-file for a noninteractive install.' >&2; exit 2
        fi
        printf '\n'
    fi
    CF_TOKEN="${CF_TOKEN%$'\r'}"
    if [[ ! "$CF_TOKEN" =~ ^[A-Za-z0-9_+/=-]{40,4096}$ ]]; then
        unset CF_TOKEN
        echo 'Invalid tunnel token format. Paste only the token, not the install command.' >&2; exit 2
    fi
    umask 022
fi

echo '[1/5] Installing OS dependencies'
dnf -y install ca-certificates curl tar xz git python3 iproute
install -d -m 0755 "$BASE"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
if [[ ! -x "$NODE_DIR/bin/node" ]]; then
    [[ ! -e "$NODE_DIR" ]] || { echo 'Incomplete Node directory exists.' >&2; exit 1; }
    ARCHIVE="node-v$NODE_VERSION-linux-$ARCH.tar.xz"
    curl --fail --silent --show-error --location --retry 3 --connect-timeout 15 \
        "https://nodejs.org/dist/v$NODE_VERSION/$ARCHIVE" -o "$TMP/$ARCHIVE"
    printf '%s  %s\n' "$EXPECTED" "$TMP/$ARCHIVE" | sha256sum -c -
    STAGE="$(mktemp -d "$BASE/.node-stage.XXXXXX")"
    tar -xJf "$TMP/$ARCHIVE" --strip-components=1 --no-same-owner -C "$STAGE"
    chmod 0755 "$STAGE"
    mv -T "$STAGE" "$NODE_DIR"
fi
export PATH="$NODE_DIR/bin:$RELEASE/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
[[ "$(node -v)" == "v$NODE_VERSION" ]]
echo '[2/5] Installing pinned DevSpace version'
install -d -m 0755 "$BASE/releases"
if [[ ! -e "$RELEASE" ]]; then
    RELEASE_STAGE="$(mktemp -d "$BASE/releases/.stage.XXXXXX")"
    if ! npm install --global --prefix "$RELEASE_STAGE" --no-audit --no-fund "@waishnav/devspace@$DEVSPACE_VERSION"; then
        rm -rf -- "$RELEASE_STAGE"
        exit 1
    fi
    chmod 0755 "$RELEASE_STAGE"
    [[ "$("$RELEASE_STAGE/bin/devspace" --version)" == "$DEVSPACE_VERSION" ]]
    mv -T "$RELEASE_STAGE" "$RELEASE"
fi
[[ "$("$RELEASE/bin/devspace" --version)" == "$DEVSPACE_VERSION" ]]
node --no-warnings -e 'const {DatabaseSync}=require("node:sqlite"); const db=new DatabaseSync(":memory:"); db.prepare("SELECT 1").get(); db.close()'

echo '[3/5] Preparing isolated service account and OAuth'
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    useradd --create-home --home-dir "$SERVICE_HOME" --user-group --shell /bin/bash "$SERVICE_USER"
fi
[[ "$(getent passwd "$SERVICE_USER" | cut -d: -f6)" == "$SERVICE_HOME" ]]
SERVICE_GROUP="$(id -gn "$SERVICE_USER")"
install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0750 "$WORKSPACE"
CFG="$SERVICE_HOME/.devspace"
# Snapshot only known configuration files, never print credentials.
install -d -m 0700 "$BASE/backups"
BACKUP="$(mktemp -d "$BASE/backups/config.XXXXXX")"
OLD_ACTIVE=0
OLD_ENABLED=0
HAD_UNIT=0
if [[ -f "$UNIT" ]]; then
    HAD_UNIT=1
    cp -a -- "$UNIT" "$BACKUP/unit"
    if systemctl is-active --quiet devspace.service; then OLD_ACTIVE=1; fi
    if systemctl is-enabled --quiet devspace.service; then OLD_ENABLED=1; fi
fi
for name in config.json config.jsonc config.json.v1.0.bak auth.json; do
    if [[ -L "$CFG/$name" ]]; then echo 'Symlinked config: refusing to modify.' >&2; exit 1; fi
    if [[ -e "$CFG/$name" ]]; then cp -a -- "$CFG/$name" "$BACKUP/$name"; fi
done
MUTATING=1
cleanup() {
    rc=$?
    trap - EXIT
    if (( rc != 0 && MUTATING == 1 )); then
        set +e
        echo 'Deployment failed. Restoring previous configuration and unit.' >&2
        systemctl stop devspace.service 2>/dev/null
        if (( OLD_ENABLED == 0 )); then systemctl disable devspace.service 2>/dev/null; fi
        for name in config.json config.jsonc config.json.v1.0.bak auth.json; do
            rm -f -- "$CFG/$name"
            if [[ -e "$BACKUP/$name" ]]; then cp -a -- "$BACKUP/$name" "$CFG/$name"; fi
        done
        if (( HAD_UNIT == 1 )); then
            install -m 0644 "$BACKUP/unit" "$UNIT"
        else
            rm -f -- "$UNIT"
        fi
        systemctl daemon-reload
        if (( OLD_ENABLED == 1 )); then systemctl enable devspace.service; fi
        if (( OLD_ACTIVE == 1 )); then systemctl start devspace.service; fi
        echo "Config backup retained: $BACKUP" >&2
    fi
    rm -rf -- "$TMP"
    exit "$rc"
}
trap cleanup EXIT
if (( HAD_UNIT == 1 )); then systemctl stop devspace.service; fi
if ss -H -ltn 'sport = :7676' | grep -q .; then
    echo 'Port 7676 is occupied after stopping previous service.' >&2; exit 1
fi
runuser -u "$SERVICE_USER" -- env -i HOME="$SERVICE_HOME" PATH="$PATH" \
    node --input-type=module - "$RELEASE/lib/node_modules/@waishnav/devspace" "$PUBLIC_URL" "$WORKSPACE" <<'NODE'
import fs from 'node:fs';
import path from 'node:path';
import {randomUUID} from 'node:crypto';
import {pathToFileURL} from 'node:url';
const [pkg, url, workspace] = process.argv.slice(2);
const {loadDevspaceFiles,writeDevspaceConfig,setDevspaceConfigValues,writeDevspaceAuth,generateOwnerToken}
  = await import(pathToFileURL(path.join(pkg,'dist','user-config.js')));
const {loadConfig}=await import(pathToFileURL(path.join(pkg,'dist','config.js')));
const files=loadDevspaceFiles();
fs.mkdirSync(files.dir,{recursive:true,mode:0o700});
fs.chmodSync(files.dir,0o700);
const config=files.config;
if(config.server.host!=='127.0.0.1'||config.server.port!==7676)
  throw Error('Existing config uses a different host/port; refusing to overwrite');
if(config.server.allowedHosts.includes('*'))
  throw Error('Existing config uses wildcard allowed hosts; refusing to proceed');
if(files.authExists&&(typeof files.auth.ownerToken!=='string'||files.auth.ownerToken.length<16))
  throw Error('Existing auth is invalid; refusing to reset');
if(!files.authExists) writeDevspaceAuth({ownerToken:generateOwnerToken()});
if(!files.configExists) {
  config.workspaces.allowedRoots=[workspace];
  config.server.trustProxy='loopback';
  if(url) config.server.publicBaseUrl=new URL(url).origin;
  writeDevspaceConfig(config);
} else {
  const edits=[{path:['server','trustProxy'],value:'loopback'}];
  if(!config.workspaces.allowedRoots.length) edits.push({path:['workspaces','allowedRoots'],value:[workspace]});
  if(url) edits.push({path:['server','publicBaseUrl'],value:new URL(url).origin});
  setDevspaceConfigValues(edits);
}
if(files.migratedLegacyConfig) {
  // Keep the previous database intact for rollback; migrate an independent copy.
  const oldState=loadConfig().stateDir;
  const newState=oldState+'-v1.1.1-'+randomUUID();
  if(fs.existsSync(oldState)) fs.cpSync(oldState,newState,{recursive:true,errorOnExist:true,force:false});
  setDevspaceConfigValues([{path:['storage','stateDir'],value:newState}]);
  console.log('Legacy JSON configuration migrated; previous state retained.');
}
const final=loadConfig();
if(final.host!=='127.0.0.1'||final.port!==7676||!final.allowedRoots.length)
  throw Error('Config validation failed');
fs.chmodSync(path.join(files.dir,'auth.json'),0o600);
fs.chmodSync(path.join(files.dir,'config.jsonc'),0o600);
console.log('Config and OAuth validated (credentials not printed).');
NODE
runuser -u "$SERVICE_USER" -- env -i HOME="$SERVICE_HOME" PATH="$PATH" \
    "$RELEASE/bin/devspace" doctor

echo '[4/5] Installing systemd service'
cat > "$TMP/devspace.service" <<EOF
$MARKER
[Unit]
Description=DevSpace MCP Server
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
User=$SERVICE_USER
Group=$SERVICE_GROUP
WorkingDirectory=$WORKSPACE
Environment=HOME=$SERVICE_HOME
Environment=PATH=$PATH
ExecStart=$RELEASE/bin/devspace serve
Restart=always
RestartSec=3
UMask=0077
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
install -m 0644 "$TMP/devspace.service" "$UNIT"
if command -v restorecon >/dev/null 2>&1; then restorecon "$UNIT"; fi
systemctl daemon-reload
systemctl restart devspace.service
echo '[5/5] Health check'
HEALTHY=0
for i in $(seq 1 30); do
    if systemctl is-active --quiet devspace.service && curl -fsS --max-time 2 http://127.0.0.1:7676/healthz >/dev/null; then
        HEALTHY=1; break
    fi
    sleep 1
done
if [[ "$HEALTHY" != 1 ]]; then
    echo 'DevSpace did not become healthy. Inspect: sudo journalctl -u devspace -n 80 --no-pager' >&2
    exit 1
fi
systemctl enable devspace.service
MUTATING=0

deploy_tunnel() (
    set -Eeuo pipefail
    set +x
    umask 077
    echo '[6/7] Installing Cloudflare named tunnel'
    local cf_asset cf_sha cf_bin cf_backup had_tunnel old_active old_enabled committed
    case "$ARCH" in
        x64) cf_asset=cloudflared-linux-amd64; cf_sha=97bb3b02d23a5980fc9c15a1a270e692da1923f103f920d5b16d4931d5ab55e7 ;;
        arm64) cf_asset=cloudflared-linux-arm64; cf_sha=b155cec3e48e489cfb8e5c602769fb8c771083018d8881d68b4d18a791567c5a ;;
        *) exit 1 ;;
    esac
    install -d -m 0755 "$BASE/tools"
    cf_bin="$BASE/tools/cloudflared-$CF_VERSION"
    if [[ -L "$cf_bin" ]]; then echo 'Unexpected cloudflared symlink.' >&2; exit 1; fi
    if [[ ! -e "$cf_bin" ]]; then
        curl -fsSL --retry 3 --connect-timeout 15 \
            "https://github.com/cloudflare/cloudflared/releases/download/$CF_VERSION/$cf_asset" -o "$TMP/cloudflared"
        printf '%s  %s\n' "$cf_sha" "$TMP/cloudflared" | sha256sum -c -
        install -m 0755 "$TMP/cloudflared" "$cf_bin"
    fi
    printf '%s  %s\n' "$cf_sha" "$cf_bin" | sha256sum -c -
    "$cf_bin" --version
    cf_backup="$(mktemp -d "$BASE/backups/tunnel.XXXXXX")"
    had_tunnel=0; old_active=0; old_enabled=0; committed=0
    if [[ -f "$TUNNEL_UNIT" ]]; then
        had_tunnel=1
        cp -a -- "$TUNNEL_UNIT" "$cf_backup/unit"
        if systemctl is-active --quiet devspace-tunnel.service; then old_active=1; fi
        if systemctl is-enabled --quiet devspace-tunnel.service; then old_enabled=1; fi
    fi
    for name in token origin; do
        if [[ -f "$TUNNEL_DIR/$name" ]]; then cp -a -- "$TUNNEL_DIR/$name" "$cf_backup/$name"; fi
    done
    rollback_tunnel() {
        local rc=$?
        trap - EXIT
        unset CF_TOKEN
        if (( committed == 0 )); then
            set +e
            echo 'Tunnel deployment did not complete; restoring previous connector configuration.' >&2
            systemctl stop devspace-tunnel.service 2>/dev/null
            if (( old_enabled == 0 )); then systemctl disable devspace-tunnel.service 2>/dev/null; fi
            for name in token origin; do
                rm -f -- "$TUNNEL_DIR/$name"
                if [[ -f "$cf_backup/$name" ]]; then cp -a -- "$cf_backup/$name" "$TUNNEL_DIR/$name"; fi
            done
            if (( had_tunnel == 1 )); then install -m 0644 "$cf_backup/unit" "$TUNNEL_UNIT"; else rm -f -- "$TUNNEL_UNIT"; fi
            systemctl daemon-reload
            if (( old_enabled == 1 )); then systemctl enable devspace-tunnel.service; fi
            if (( old_active == 1 )); then systemctl start devspace-tunnel.service; fi
            echo 'DevSpace local service remains installed. Check: sudo journalctl -u devspace-tunnel -n 60 --no-pager' >&2
        fi
        exit "$rc"
    }
    trap rollback_tunnel EXIT
    if (( had_tunnel == 1 )); then systemctl stop devspace-tunnel.service; fi
    if ss -H -ltn 'sport = :20246' | grep -q .; then
        echo 'Cloudflared metrics port 20246 is occupied.' >&2; exit 1
    fi
    install -d -m 0700 "$TUNNEL_DIR"
    chown root:root "$TUNNEL_DIR"; chmod 0700 "$TUNNEL_DIR"
    printf '%s\n' "$CF_TOKEN" > "$TMP/tunnel-token"
    unset CF_TOKEN
    install -o root -g root -m 0600 "$TMP/tunnel-token" "$TUNNEL_DIR/token"
    rm -f -- "$TMP/tunnel-token"
    printf '%s\n' "$PUBLIC_URL" > "$TMP/tunnel-origin"
    install -o root -g root -m 0600 "$TMP/tunnel-origin" "$TUNNEL_DIR/origin"
    cat > "$TMP/devspace-tunnel.service" <<EOF
$TUNNEL_MARKER
[Unit]
Description=DevSpace Cloudflare Named Tunnel
Wants=network-online.target devspace.service
After=network-online.target devspace.service
StartLimitIntervalSec=120
StartLimitBurst=5

[Service]
Type=simple
DynamicUser=yes
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
UMask=0077
LoadCredential=tunnel-token:$TUNNEL_DIR/token
ExecStart=$cf_bin tunnel --no-autoupdate --protocol http2 --metrics $CF_METRICS run --token-file %d/tunnel-token
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    install -m 0644 "$TMP/devspace-tunnel.service" "$TUNNEL_UNIT"
    if command -v restorecon >/dev/null 2>&1; then restorecon -R "$TUNNEL_DIR"; restorecon "$TUNNEL_UNIT"; fi
    systemctl daemon-reload
    systemctl restart devspace-tunnel.service
    echo '[7/7] Checking tunnel readiness and public HTTPS route'
    local ready=0
    for i in $(seq 1 45); do
        if systemctl is-active --quiet devspace-tunnel.service && curl -fsS --max-time 2 "http://$CF_METRICS/ready" >/dev/null 2>&1; then ready=1; break; fi
        sleep 2
    done
    if (( ready != 1 )); then
        echo 'Tunnel did not connect. Check token and outbound TCP 7844 connectivity.' >&2; exit 1
    fi
    systemctl enable devspace-tunnel.service
    committed=1
    rm -f -- "$TUNNEL_DIR/pending-enrollment.json"
    if curl -fsS --max-time 15 "$PUBLIC_URL/healthz" -o "$TMP/public-health.json" &&
        node -e 'const h=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));if(h.ok!==true||h.name!=="devspace")process.exit(1)' "$TMP/public-health.json"; then
        echo "Public health check passed: $PUBLIC_URL/healthz"
        echo "MCP URL: $PUBLIC_URL/mcp"
    else
        echo 'Tunnel is connected, but the public health check did not pass.' >&2
        echo "In Cloudflare Zero Trust, route $PUBLIC_URL to HTTP http://127.0.0.1:7676; check DNS and Access rules." >&2
        echo "Then verify: curl -fsS $PUBLIC_URL/healthz" >&2
        echo "MCP URL after public routing works: $PUBLIC_URL/mcp"
    fi
)
if (( USE_TUNNEL == 1 )); then
    deploy_tunnel
    unset CF_TOKEN
fi

echo "DevSpace $DEVSPACE_VERSION is active: http://127.0.0.1:7676/mcp"
if (( USE_TUNNEL == 0 )) && [[ -n "$PUBLIC_URL" ]]; then
    echo "MCP endpoint: $PUBLIC_URL (append /mcp to the HTTPS origin)"
elif (( USE_TUNNEL == 0 )); then
    echo 'Configure the HTTPS proxy/Tunnel and rerun with --url, or use --tunnel.'
fi
echo 'Owner password (view locally only): sudo cat /home/devspace/.devspace/auth.json'
echo 'SELinux and firewall were not changed. No sudo rights were granted to the service user.'
