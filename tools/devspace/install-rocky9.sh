#!/usr/bin/env bash
# Rocky Linux 9, standalone DevSpace deployment. No device-specific credentials.
set -Eeuo pipefail
umask 022
trap 'echo "Installation failed at line $LINENO" >&2' ERR

DEVSPACE_VERSION=1.0.8
NODE_VERSION=24.21.0
BASE=/opt/devspace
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
if [[ -e "$UNIT" || -L "$UNIT" ]]; then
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
dnf -y install ca-certificates curl tar xz git gcc-c++ make python3 iproute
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
export PATH="$NODE_DIR/bin:$BASE/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
[[ "$(node -v)" == "v$NODE_VERSION" ]]
echo '[2/5] Installing pinned DevSpace version'
INSTALLED="$(node -e 'try {console.log(require(process.argv[1]).version)} catch {}' "$BASE/lib/node_modules/@waishnav/devspace/package.json")"
if [[ "$INSTALLED" != "$DEVSPACE_VERSION" || ! -x "$BASE/bin/devspace" ]]; then
    npm install --global --prefix "$BASE" --no-audit --no-fund "@waishnav/devspace@$DEVSPACE_VERSION"
fi
[[ "$("$BASE/bin/devspace" --version)" == "$DEVSPACE_VERSION" ]]
node -e 'const m=require(process.argv[1]); const db=new m(":memory:"); db.prepare("SELECT 1").get(); db.close()' \
    "$BASE/lib/node_modules/@waishnav/devspace/node_modules/better-sqlite3"

echo '[3/5] Preparing isolated service account and OAuth'
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    useradd --create-home --home-dir "$SERVICE_HOME" --user-group --shell /bin/bash "$SERVICE_USER"
fi
[[ "$(getent passwd "$SERVICE_USER" | cut -d: -f6)" == "$SERVICE_HOME" ]]
SERVICE_GROUP="$(id -gn "$SERVICE_USER")"
install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0750 "$WORKSPACE"
runuser -u "$SERVICE_USER" -- env HOME="$SERVICE_HOME" PATH="$PATH" \
    node - "$PUBLIC_URL" "$WORKSPACE" <<'NODE'
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {randomBytes,randomUUID} = require('node:crypto');
const [url, workspace] = process.argv.slice(2);
const dir = path.join(os.homedir(),'.devspace');
fs.mkdirSync(dir,{recursive:true,mode:0o700});
fs.chmodSync(dir,0o700);
function write(name,value) {
  const dst = path.join(dir,name);
  const tmp = dst+'.'+randomUUID();
  fs.writeFileSync(tmp,JSON.stringify(value,null,2)+'\n',{mode:0o600,flag:'wx'});
  fs.renameSync(tmp,dst);
}
function read(name) {
  const p=path.join(dir,name);
  return fs.existsSync(p) ? JSON.parse(fs.readFileSync(p,'utf8')) : null;
}
let config=read('config.json');
let auth=read('auth.json');
if(config && (config.host !== '127.0.0.1' || config.port !== 7676)) {
  throw new Error('Existing config uses different host/port; refusing to overwrite');
}
if(auth && (typeof auth.ownerToken !== 'string' || auth.ownerToken.length < 16)) {
  throw new Error('Existing auth configuration is invalid; refusing to reset');
}
if(!config) {
  config={host:'127.0.0.1',port:7676,publicBaseUrl:null,allowedRoots:[workspace]};
  if(url) config.publicBaseUrl=new URL(url).origin;
  write('config.json',config);
} else if(url) {
  config.publicBaseUrl=new URL(url).origin;
  write('config.json',config);
}
if(!auth) write('auth.json',{ownerToken:randomBytes(32).toString('base64url')});
fs.chmodSync(path.join(dir,'auth.json'),0o600);
fs.chmodSync(path.join(dir,'config.json'),0o600);
NODE
runuser -u "$SERVICE_USER" -- env HOME="$SERVICE_HOME" PATH="$PATH" \
    "$BASE/bin/devspace" doctor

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
Environment=DEVSPACE_TOOL_MODE=full
Environment=DEVSPACE_TRUST_PROXY=1
Environment=HOST=127.0.0.1
Environment=PORT=7676
ExecStart=$BASE/bin/devspace serve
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
systemctl enable devspace.service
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
echo "DevSpace $DEVSPACE_VERSION is active: http://127.0.0.1:7676/mcp"
if [[ -n "$PUBLIC_URL" ]]; then
    echo "MCP endpoint: $PUBLIC_URL (append /mcp to the HTTPS origin)"
else
    echo 'Configure the HTTPS proxy/Tunnel and rerun with --url before connecting remotely.'
fi
echo 'Owner password (view locally only): sudo cat /home/devspace/.devspace/auth.json'
echo 'SELinux and firewall were not changed. No sudo rights were granted to the service user.'
