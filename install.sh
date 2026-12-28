#!/usr/bin/env bash
# Only for a NEW, dedicated Ubuntu CVM. No Git checkout, SSH or old node access.
set +x
# Install the complete QT application on an empty host. No SSH, no old server.
# Console only: sudo bash install-qt.sh
set -Eeuo pipefail
unset PYTHONOPTIMIZE PYTHONPATH PYTHONHOME
cd /
umask 077
export HOME=/root
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C.UTF-8
unset DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG COMPOSE_FILE COMPOSE_PROJECT_NAME QT_IMAGE BIND_ADDR PORT APP_ROLE
volume=/data
root=$volume/qt-new
state=/etc/qt-new
repo=ccr.ccs.tencentyun.com/forcemind/limit-up-sniper-live
digest=sha256:af4ac94ae1163a5b1fc617811862cba1b750848441646a8db935d93cc0cfd128
revision=15ad425f06af98a39260889c0757f914ffbf17e3
archive_sha=eb0ab1c7a8646469ec6a817ac0b95f662be8b1ac9442c719cbec6f5fd22b240a
install_image="$repo@$digest"
from_source=0
fail(){ printf '停止：%s\n' "$*" >&2; exit 1; }
ask(){ read -r -p "$1" reply </dev/tty || fail '需要交互式控制台'; }
empty_dir(){ [[ ! -L "$1" ]] && { [[ ! -e "$1" ]] || [[ -d "$1" && -z "$(ls -A "$1")" ]]; }; }
# lsblk JSON is passed on stdin. Never select by the vdb name or size alone.
candidate(){
  python3 -c '
import json,sys
devs=json.load(sys.stdin)["blockdevices"]
roots=[d for d in devs if d["type"]=="disk"]
def mounts(d):
    return [m for m in d.get("mountpoints",[]) if m]+[m for c in d.get("children",[]) for m in mounts(c)]
if len(roots)!=2 or sum("/" in mounts(d) for d in roots)!=1: sys.exit(1)
ds=[d for d in roots if not mounts(d) and not d.get("children") and not d["ro"]
    and not d["fstype"] and not d["pttype"] and int(d["size"])==200*1024**3]
if len(ds)!=1: sys.exit(1)
print(ds[0]["path"])
'
}
blank_disk(){
  local dev sig holders rc=0
  dev=$(lsblk -bJ -o PATH,TYPE,SIZE,RO,FSTYPE,PTTYPE,MOUNTPOINTS | candidate) || return 1
  [[ "$dev" =~ ^/dev/(vd[a-z]+|sd[a-z]+|nvme[0-9]+n[0-9]+)$ && -b "$dev" ]] || return 1
  holders=$(ls -A "/sys/class/block/$(basename "$dev")/holders") || return 1
  [[ -z "$holders" ]] || return 1
  sig=$(wipefs -n --noheadings -o TYPE "$dev") || return 1
  [[ -z "$sig" ]] || return 1
  blkid -p "$dev" >/dev/null 2>&1 || rc=$?
  [[ $rc == 2 ]] || return 1
  echo "$dev"
}
choose_volume(){
  volume=/data
  if [[ -f $state/volume ]]; then
    volume=$(cat "$state/volume")
    [[ "$volume" == /data || "$volume" == /mnt/datadisk0 ]] || fail '数据盘记录无效'
  elif [[ ! -f $state/uuid ]] && mountpoint -q /mnt/datadisk0; then
    if mountpoint -q /data; then fail '同时发现两块已挂载盘，请先核对'; fi
    volume=/mnt/datadisk0
  fi
  root="$volume/qt-new"
}
# Tencent Cloud may have already formatted and mounted the data disk.
# Never reach the bare-disk path for this mount, even on a later retry.
cloud_disk(){
  local dev configured actual
  mountpoint -q "$volume" && [[ ! -L "$volume" ]] || fail '云数据盘未挂载，停止'
  dev=$(findmnt -n -o SOURCE -M "$volume")
  [[ "$dev" == /dev/* && -b "$dev" ]] || fail '数据盘不是独立块设备'
  [[ $(lsblk -bdno SIZE "$dev") == 214748364800 && $(lsblk -dno TYPE "$dev") == disk ]] || fail '需要独立的 200 GiB 整盘'
  [[ $(findmnt -n -o FSROOT -M "$volume") == / ]] || fail '挂载来源不是文件系统根目录'
  findmnt -rn -M "$volume" -O rw >/dev/null || fail '云数据盘不可写'
  actual=$(findmnt -n -o UUID -M "$volume")
  [[ "$actual" =~ ^[a-fA-F0-9-]{36}$ ]] || fail '未识别云盘 UUID'
  uuid=$actual
  if [[ -f $state/uuid ]]; then
    [[ $(cat "$state/uuid") == "$actual" ]] || fail '数据盘 UUID 已变更'
  fi
  verify_mount || fail '需要与系统盘分开的 ext4 挂载'
  [[ $(stat -c %u "$volume") == 0 && -z "$(find "$volume" -maxdepth 0 -perm /022 -print)" ]] || fail '挂载目录必须归 root 且不可供其他用户写入'
  if findmnt --fstab -rn -M "$volume" >/dev/null; then
    configured=$(findmnt --fstab --evaluate -n -o SOURCE -M "$volume")
    [[ $(readlink -f "$configured") == "$(readlink -f "$dev")" ]] || fail '开机挂载与当前设备不一致'
  else
    echo '未发现现有 fstab 条目。Docker 仅在此路径确实挂载时才会启动，请核实云盘开机挂载。'
  fi
  if [[ ! -f $state/started ]]; then
    for path in "$root" "$volume/docker" "$volume/containerd"; do
      [[ ! -e "$path" && ! -L "$path" ]] || fail "目标已存在：$path"
    done
    echo "识别到 $dev，200 GiB，ext4，已挂载 $volume。仅新建 qt-new、docker、containerd 目录。"
    ask '确认使用该盘，不格式化、不卸载。输入 USE：'
    [[ "$reply" == USE ]] || fail '取消'
    printf '%s\n' "$volume" > "$state/volume"
    printf '%s\n' "$uuid" > "$state/uuid"
  fi
}
verify_mount(){
  mountpoint -q "$volume" && [[ "$(findmnt -n -o UUID -M "$volume")" == "$uuid" ]] &&
    [[ "$(findmnt -n -o FSTYPE -M "$volume")" == ext4 ]] && [[ "$(stat -c %d "$volume")" != "$(stat -c %d /)" ]]
}
disk(){
  if [[ $volume == /mnt/datadisk0 ]]; then cloud_disk; return; fi
  local dev
  if [[ ! -f $state/uuid ]]; then
    [[ ! -L /data ]] || fail '/data 是链接'
    if mountpoint -q /data; then
      uuid=$(findmnt -n -o UUID -M /data)
      [[ "$uuid" =~ ^[a-fA-F0-9-]{36}$ ]] && verify_mount || fail '需要独立 ext4 数据盘'
      [[ -z "$(ls -A /data | grep -vx lost+found || true)" ]] || fail '/data 已有内容'
      [[ $(findmnt --fstab -n -o SOURCE -M /data) == "UUID=$uuid" ]] || fail '请确认 /data 已按 UUID 持久挂载'
      [[ $(df -B1 --output=size /data | tail -1) -ge 150000000000 ]] || fail '已挂载数据盘小于 150 GB，请核实'
      ask '使用当前已挂载的空 /data，不格式化。确认输入 USE：'
      [[ "$reply" == USE ]] || fail '取消'
    else
      empty_dir /data || fail '/data 非空'
      if findmnt --fstab -n -M /data >/dev/null; then fail '已有 /data 挂载配置，请先核实'; fi
      dev=$(blank_disk) || fail '未找到唯一可安全识别的 200 GiB 裸盘。请检查分区、挂载及容量，未格式化。'
      if grep -Fq "$dev" /etc/fstab; then fail '设备已在 fstab 中'; fi
      echo "仅限刚购买、从未写过数据的新盘。格式化将破坏 $dev 上的内容，未检测到文件系统也不代表没有数据。"
      ask "在云控制台核对后输入 FORMAT $dev，其他输入取消："
      [[ "$reply" == "FORMAT $dev" ]] || fail '取消'
      [[ "$(blank_disk)" == "$dev" ]] || fail '磁盘状态已改变'
      mkfs.ext4 -F -q -L QT_NEW_DATA "$dev" </dev/null
      udevadm settle
      uuid=$(blkid -s UUID -o value "$dev")
      [[ "$uuid" =~ ^[a-fA-F0-9-]{36}$ ]] || fail 'UUID 读取失败'
    fi
    echo "$uuid" > "$state/uuid"
  fi
  uuid=$(cat "$state/uuid")
  [[ "$uuid" =~ ^[a-fA-F0-9-]{36}$ ]] || fail '无效 UUID'
  if ! findmnt --fstab -n -M /data >/dev/null; then
    [[ ! -e $state/fstab.before ]] || fail 'fstab 状态变化，请检查备份'
    cp -p /etc/fstab "$state/fstab.before"
    printf '\nUUID=%s /data ext4 defaults,nofail 0 2\n' "$uuid" >> /etc/fstab
    systemctl daemon-reload
  fi
  [[ $(findmnt --fstab -n -o SOURCE -M /data) == "UUID=$uuid" ]] || fail '/data 配置冲突'
  if ! mountpoint -q /data; then
    empty_dir /data || fail '挂载点非空'
    mkdir -p /data
    mount /data
  fi
  verify_mount || fail '挂载校验失败'
  [[ $(stat -c '%u' /data) == 0 && ! -L /data ]] || fail '数据盘权限异常'
  [[ -z "$(find /data -maxdepth 0 -perm /022 -print)" ]] || fail '/data 可被非管理员写入'
}
check_base(){
  [[ $EUID == 0 && -d /run/systemd/system ]] || fail '请在 Ubuntu 新机使用 sudo bash'
  source /etc/os-release
  [[ "$ID" == ubuntu && "$VERSION_ID" =~ ^(24|26)\.04$ && $(uname -m) == x86_64 ]] || fail '仅支持 Ubuntu 24.04/26.04 x86-64'
  [[ ! -L $state ]] || fail '配置目录异常'
  exec 9>/run/qt-new-install.lock
  flock -n 9 || fail '另一个安装正在运行'
  if [[ ! -f $state/packages && ! -f $state/started ]]; then
    [[ -f $state/owner ]] || empty_dir "$state" || fail '已存在同名配置'
    for cmd in docker dockerd containerd nginx; do
      if command -v "$cmd" >/dev/null; then fail "检测到 $cmd，拒绝覆盖已有环境"; fi
    done
    for dir in /var/lib/docker /var/lib/containerd /etc/docker /etc/nginx /etc/containerd /opt/tf-qt; do
      empty_dir "$dir" || fail "$dir 已有内容"
    done
    [[ ! -e /etc/systemd/system/qt-new-update.path && ! -e /etc/systemd/system/qt-new-update.service ]] || fail '已有运维服务'
    [[ -z "$(ss -H -ltn 'sport = :3018 or sport = :8443')" ]] || fail '端口 3018 或 8443 已占用'
    install -d -m 700 "$state"
    if [[ ! -f $state/owner ]]; then cat /etc/machine-id > "$state/owner"; fi
  fi
  cmp -s /etc/machine-id "$state/owner" || fail '本机与安装标记不一致'
}
packages(){
  if [[ ! -f $state/packages ]]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-cache show docker-compose-v2 >/dev/null || fail '需要 Ubuntu universe 的 docker-compose-v2'
    # Standard data paths stay on the data volume, including containerd image storage.
    for name in docker containerd; do
      install -d -m 700 "$volume/$name"
      local path="/var/lib/$name"
      if [[ ! -L "$path" ]]; then
        if [[ -d "$path" ]]; then rmdir "$path" || fail "$path 非空"; fi
        [[ ! -e "$path" ]] || fail "$path 已存在，请核实"
        ln -s "$volume/$name" "$path"
      fi
      [[ $(readlink -f "$path") == "$volume/$name" ]] || fail "$path 不匹配"
      install -d "/etc/systemd/system/$name.service.d"
      printf '[Unit]\nRequiresMountsFor=%s\nConditionPathIsMountPoint=%s\n' "$volume" "$volume" > "/etc/systemd/system/$name.service.d/qt-new.conf"
    done
    systemctl daemon-reload
    # Don't serve nginx's default site during package installation.
    systemctl mask --runtime nginx.service
    trap 'systemctl unmask --runtime nginx.service >/dev/null 2>&1 || true; cleanup_source' EXIT
    apt-get install -y --no-install-recommends ca-certificates curl openssl git docker.io docker-compose-v2 nginx
    if [[ -L /etc/nginx/sites-enabled/default && $(readlink -f /etc/nginx/sites-enabled/default) == /etc/nginx/sites-available/default ]]; then
      unlink /etc/nginx/sites-enabled/default
    fi
    systemctl unmask --runtime nginx.service
    trap cleanup_source EXIT
    touch "$state/packages"
  fi
  systemctl enable --now docker
  docker compose version
  [[ $(readlink -f "$(docker info -f '{{.DockerRootDir}}')") == "$volume/docker" ]] || fail 'Docker 数据目录不在数据盘'
}

# The signed ticket is read via stdin, never as a sudo/curl argument.
source_download(){
  local ticket
  export -n ticket
  IFS= read -r ticket || fail '缺少临时下载授权'
  [[ ${#ticket} -ge 8 && ${#ticket} -le 2048 && "$ticket" =~ ^[A-Za-z0-9_.-]+$ ]] || fail '临时下载授权格式错误'
  echo '正在下载固定版本，请勿分享终端内容。'
  printf 'url = "https://codeload.github.com/ForceMind/limit-up-sniper-live/legacy.tar.gz/%s?token=%s"\n' "$revision" "$ticket" |
    curl -qfs --proto '=https' --connect-timeout 15 --max-time 180 --max-filesize 12000000 --retry 1 \
      --output "$stage/release.tgz" --config - || fail '下载失败或链接过期，请检查 GitHub 网络后重新生成命令'
  unset ticket
  printf '%s  %s\n' "$archive_sha" "$stage/release.tgz" | sha256sum -c --status - ||
    fail '源码归档与已验证的 0.1.348 不一致，已停止'
}
source_prepare(){
  stage=$(mktemp -d "$state/build.XXXXXXXX")
  trap cleanup_source EXIT
  source_download
  exec </dev/null
}
cleanup_source(){
  if [[ ${stage:-} == "$state"/build.???????? && -d $stage && ! -L $stage ]]; then
    rm -rf -- "$stage"
    stage=
  fi
}
# Resolve only public runtime bases. Never send application data to these mirrors.
base_image(){
  local name=$1 sum=$2 registry ref
  for registry in mirror.ccs.tencentyun.com docker.io; do
    ref="$registry/library/$name@sha256:$sum"
    if docker pull --platform linux/amd64 "$ref" >&2 &&
       [[ $(docker image inspect -f '{{.Architecture}}' "$ref") == amd64 ]]; then
      printf '%s\n' "$ref"
      return
    fi
  done
  fail "无法取得原构建的 $name 基础镜像"
}
build_local(){
  local node python prefix="ForceMind-limit-up-sniper-live-$revision" ctx="$stage/context"
  mkdir "$ctx"
  ( umask 022
    tar -xzf "$stage/release.tgz" --no-same-owner --strip-components=1 -C "$ctx" \
      "$prefix"/{Dockerfile,.dockerignore,README.md,VERSION,tiers.yaml,frontend,backend/app,backend/user_frontend,backend/user_frontend_desktop,backend/pyproject.toml,backend/uv.lock,docker-compose.yml,docker-compose.split.yml,remote-update.sh,qt2.sh,deploy-qt.sh,.env.example}
  )
  [[ $(cat "$ctx/VERSION") == 0.1.348 ]] || fail '源码版本错误'
  if ! docker buildx version >/dev/null 2>&1 && apt-cache show docker-buildx >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends docker-buildx
  fi
  node=$(base_image node fb4cd12c85ee03686f6af5362a0b0d56d50c58a04632e6c0fb8363f609372293)
  python=$(base_image python 460ebf263e489b10d56154d7e3f4380623a3dbbb28c1c71d49a0a9766864801d)
  sed -i -e "s|^FROM node:20-alpine |FROM $node |" -e "s|^FROM python:3.11-slim |FROM $python |" "$ctx/Dockerfile"
  echo '在本机从已校验的源码构建 QT 0.1.348，不推送镜像。'
  docker build --pull=false \
    --label "org.opencontainers.image.revision=$revision" --tag "$install_image" "$ctx"
  cleanup_source
  trap - EXIT
}
image(){
  local tag="$repo:qt-main" expected="$install_image"
  cid=
  if (( from_source )); then
    build_local
  elif ! docker image inspect "$expected" >/dev/null 2>&1; then
    if ! docker pull "$tag"; then
      echo '如报 unauthorized，请在此输入腾讯云 TCR 镜像拉取用户名和仓库访问凭据。非鉴权故障可直接回车退出。'
      ask 'TCR 用户名（不要填云账户密码）：'
      [[ -n "$reply" ]] || fail '未拉取镜像'
      docker login ccr.ccs.tencentyun.com --username "$reply" </dev/tty
      docker pull "$tag"
    fi
    if ! docker image inspect "$expected" >/dev/null 2>&1; then
      docker pull "$expected" || fail '无法验证首装镜像，请确认 0.1.348 仍可拉取'
    fi
  fi
  [[ $(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$expected") == "$revision" ]] || fail '镜像提交不匹配'
  [[ $(docker image inspect -f '{{.Architecture}}' "$expected") == amd64 ]] || fail '镜像架构不匹配'
  install_id=$(docker image inspect -f '{{.Id}}' "$expected")
  [[ $install_id =~ ^sha256:[a-f0-9]{64}$ ]] || fail '无法读取本地镜像 ID'
  cid=$(docker create "$install_id")
  trap 'docker rm -v "$cid" >/dev/null 2>&1 || true' EXIT
  docker cp "$cid:/deploy-files/." "$root/"
  docker cp "$cid:/app/tiers.yaml" "$root/tiers.yaml"
  docker rm -v "$cid" >/dev/null
  trap - EXIT
  [[ $(cat VERSION) == 0.1.348 && -s remote-update.sh && -s docker-compose.yml && -f tiers.yaml ]] || fail '编排文件不完整'
}
configure(){
  if [[ ! -s .env ]]; then
    [[ ! -e data/user_data/auth.json ]] || fail '已有账户配置，拒绝重建密钥'
    local pass key lic
    pass=$(openssl rand -hex 14)
    key=$(openssl rand -hex 32)
    lic=''
    if (( ! from_source )); then
      read -r -s -p '新机独立必盈 license（可回车留空，勿与旧机争用配额）：' lic </dev/tty
      echo
    fi
    [[ "$lic" =~ ^[A-Za-z0-9_.:/+=-]*$ ]] || fail 'license 格式不支持，请留空后在界面配置'
    cat > .env.tmp <<ENV
DATA_PROVIDER=biying
BIYING_LICENSE=$lic
AI_PROVIDER=openai_compat
AI_BASE_URL=https://api.deepseek.com/v1
AI_MODEL=deepseek-v4-flash
HOST=0.0.0.0
BIND_ADDR=127.0.0.1
PORT=3018
COOKIE_SECURE=1
TRUST_CF_CONNECTING_IP=0
AUTH_PASSWORD=$pass
REMOTE_API_KEY=$key
QT_IMAGE=$repo:qt-main
ENV
    chmod 600 .env.tmp
    mv .env.tmp .env
  fi
  grep -qx 'BIND_ADDR=127.0.0.1' .env || fail '绑定地址发生变化'
  cat >docker-compose.override.yml <<'YML'
services:
  app:
    mem_limit: 6g
YML
  if [[ ! -s $state/server.crt ]]; then
    openssl req -x509 -newkey rsa:3072 -nodes -days 365 -subj "/CN=$ip" \
      -addext "subjectAltName=IP:$ip" -keyout "$state/server.key" -out "$state/server.crt" 2>/dev/null
  fi
  openssl x509 -in "$state/server.crt" -checkip "$ip" -noout | grep -Fq 'does match' || fail '证书 IP 不符'
}
check(){
  local base=$1 key
  local -a opts=(-q --noproxy '*' -fsS --max-time 12)
  if [[ "$base" == https:* ]]; then
    opts+=(--cacert "$state/server.crt" --resolve "$ip:8443:127.0.0.1")
  fi
  curl "${opts[@]}" "$base/health" | python3 -c 'import json,sys; h=json.load(sys.stdin);assert h["status"]=="ok" and h["version"]=="0.1.348"' || return 1
  curl "${opts[@]}" "$base/api/auth/status" | python3 -c 'import json,sys;assert json.load(sys.stdin)["configured"]' || return 1
  key=$(sed -n 's/^REMOTE_API_KEY=//p' .env)
  [[ "$key" =~ ^[a-f0-9]{64}$ ]] || return 1
  printf 'X-API-Key: %s\n' "$key" | curl "${opts[@]}" -H @- "$base/api/remote/status" |
    python3 -c 'import json,sys;assert json.load(sys.stdin)["enabled"]' || return 1
  printf 'X-API-Key: %s\n' "$key" | curl "${opts[@]}" -H @- -H 'Content-Type: application/json' \
    -d '{"task":"machine_info"}' "$base/api/remote/task" |
    python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["task"]=="machine_info";print("CPU:",d["cpu"]["logical"],d["cpu"]["features"])' || return 1
  curl "${opts[@]}" -o /dev/null "$base/admin/" || return 1
  curl "${opts[@]}" -o /dev/null "$base/" || return 1
  local code
  code=$(curl "${opts[@]}" -o /dev/null -w '%{http_code}' "$base/api/remote/status" 2>/dev/null || true)
  [[ "$code" == 401 || "$code" == 403 ]]
}
gateway(){
  cat > /etc/nginx/sites-available/qt-new <<'NGINX'
server {
  listen 8443 ssl;
  server_name _;
  ssl_certificate /etc/qt-new/server.crt;
  ssl_certificate_key /etc/qt-new/server.key;
  ssl_protocols TLSv1.2 TLSv1.3;
  server_tokens off;
  access_log off;
  client_max_body_size 48m;
  location / {
    proxy_pass http://127.0.0.1:3018;
    proxy_http_version 1.1;
    proxy_set_header Host $http_host;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header CF-Connecting-IP "";
    proxy_set_header Forwarded "";
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection $qt_connection;
    proxy_buffering off;
    proxy_read_timeout 300s;
  }
}
NGINX
  echo 'map $http_upgrade $qt_connection { default upgrade; "" close; }' > /etc/nginx/conf.d/qt-upgrade.conf
  ln -sfn /etc/nginx/sites-available/qt-new /etc/nginx/sites-enabled/qt-new
  nginx -t
  systemctl enable nginx
  systemctl reload-or-restart nginx
}
watcher(){
  cat >/etc/systemd/system/qt-new-update.service <<SERVICE
[Unit]
Description=QT update on authenticated request
After=docker.service
RequiresMountsFor=$volume
ConditionPathIsMountPoint=$volume
ConditionPathExists=$root/data/.remote-update-trigger
[Service]
Type=oneshot
WorkingDirectory=$root
Environment=HOME=/root
ExecStart=/bin/bash $root/remote-update.sh
TimeoutStartSec=30min
SERVICE
  cat >/etc/systemd/system/qt-new-update.path <<UNIT
[Unit]
Description=Watch QT update requests
RequiresMountsFor=$volume
[Path]
PathExists=$root/data/.remote-update-trigger
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable --now qt-new-update.path
  systemctl is-active --quiet qt-new-update.path
}
pair(){
  [[ -t 1 ]] || fail '请在私密交互终端查看配对码'
  local pin key
  pin=$(openssl x509 -in "$state/server.crt" -outform der | sha256sum | cut -d' ' -f1)
  key=$(sed -n 's/^REMOTE_API_KEY=//p' .env)
  [[ "$key" =~ ^[a-f0-9]{64}$ ]] || fail '密钥格式异常'
  printf '新机 https://%s:8443/  证书 SHA256 %s\n' "$ip" "$pin"
  echo '以下为私密配对码，仅粘贴到本机配对工具。不要截图或发到聊天。'
  printf '%s.%s.%s\n' "$ip" "$pin" "$key"
}
main(){
  check_base
  choose_volume
  [[ -t 1 ]] || fail '必须通过私密控制台交互安装'
  if [[ ${1:-} == pair || -f $state/done ]]; then
    uuid=$(cat "$state/uuid")
    verify_mount || fail '数据盘未就绪'
    cd "$root"
    ip=$(cat "$state/ip")
    [[ -f $state/done ]] || fail '安装尚未完成'
    pair
    return
  fi
  echo '仅限全新专用服务器。请先在腾讯云安全组限制 8443/TCP 仅自己的公网 IP 可访问，不开放 3018。'
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS
  if [[ ! -f $state/ip ]]; then
    ask '输入这台新服务器的公网 IPv4（用于 HTTPS 证书）：'
    python3 -c 'import ipaddress,sys;assert ipaddress.IPv4Address(sys.argv[1]).is_global' "$reply" || fail '需要公网 IPv4'
    echo "$reply" > "$state/ip"
  fi
  ip=$(cat "$state/ip")
  echo "HTTPS 证书使用公网 IPv4：$ip"
  disk
  if [[ ! -f $state/started ]]; then
    for path in "$root" "$volume/docker" "$volume/containerd"; do
      empty_dir "$path" || fail '检测到已有数据'
    done
    touch "$state/started"
  fi
  if [[ ${1:-} == --source ]]; then
    from_source=1
    install_image="qt-local:$revision"
    source_prepare
  fi
  packages
  [[ ! -L "$root" && ! -L "$root/data" ]] || fail '部署目录不能为符号链接'
  install -d -m 700 "$root" "$root/data"
  cd "$root"
  image
  configure
  QT_IMAGE="$install_image" docker compose up --no-build --pull never -d
  local cid
  cid=$(QT_IMAGE="$install_image" docker compose ps -q app)
  [[ -n "$cid" && $(docker inspect -f '{{.Image}}' "$cid") == "$install_id" ]] || fail '运行容器与安装镜像不匹配'
  [[ -n "$cid" && $(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$cid") == "$revision" ]] || fail '运行镜像校验失败'
  [[ $(docker port "$cid" 3018/tcp) == 127.0.0.1:3018 ]] || fail '端口未隔离'
  for _ in {1..90}; do
    if curl -q --noproxy '*' -fs --max-time 3 http://127.0.0.1:3018/health >/dev/null; then break; fi
    sleep 2
  done
  check http://127.0.0.1:3018 || fail '本机服务、登录保护或运维接口检查失败'
  gateway
  check "https://$ip:8443" || fail 'HTTPS 检查失败'
  watcher
  touch "$state/done"
  echo "管理入口 https://$ip:8443/admin/"
  echo 'QT 0.1.348 安装完成。请妥善保管下方初始管理员密码，首次登录后修改。'
  sed -n 's/^AUTH_PASSWORD=/初始管理员密码：/p' .env
  pair
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
