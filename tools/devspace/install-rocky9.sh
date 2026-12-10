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
MARKER='# Managed by install-devspace-rocky9.sh'

usage() {
    echo "Usage: sudo bash install-rocky9.sh [--url https://mcp.example.com]"
    echo "Installs DevSpace $DEVSPACE_VERSION on Rocky Linux 9 with loopback port 7676."
}
while (( $# )); do
    case "$1" in
        --url)
            [[ $# -ge 2 ]] || { usage >&2; exit 2; }
            PUBLIC_URL="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
if [[ -n "$PUBLIC_URL" && ! "$PUBLIC_URL" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?/?$ ]]; then
    echo 'Use an HTTPS origin without a path, query, or credentials.' >&2
    exit 2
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
echo "DevSpace $DEVSPACE_VERSION is active: http://127.0.0.1:7676/mcp"
if [[ -n "$PUBLIC_URL" ]]; then
    echo "MCP endpoint: $PUBLIC_URL (append /mcp to the HTTPS origin)"
else
    echo 'Configure the HTTPS proxy/Tunnel and rerun with --url before connecting remotely.'
fi
echo 'Owner password (view locally only): sudo cat /home/devspace/.devspace/auth.json'
echo 'SELinux and firewall were not changed. No sudo rights were granted to the service user.'
