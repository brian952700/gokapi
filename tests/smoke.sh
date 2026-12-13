#!/usr/bin/env bash
set -Eeuo pipefail
[[ ${GK_DISPOSABLE_TEST:-} == 1 && -f /.dockerenv && ! -e /usr/local/bin/gokapi &&
    ! -e /var/lib/gokapi && ! -e /etc/gokapi ]] || { echo 'Only run inside a fresh CI container.' >&2; exit 2; }
trap 'echo "Smoke test failed at line $LINENO" >&2' ERR
pid() { systemctl show -p MainPID --value gokapi; }
reject() {
  if "$@"; then echo "Unexpected success: $*" >&2; exit 1; fi
}

touch /usr/local/bin/gokapi
reject bash gokapi.sh purge --yes
test -f /usr/local/bin/gokapi
rm /usr/local/bin/gokapi
systemd-socket-activate -l 127.0.0.1:12345 /bin/true &
holder=$!
sleep 1
GOKAPI_PORT=12345 reject bash gokapi.sh install 2>conflict.log
grep -F "已被其他进程占用" conflict.log
kill "$holder"
test ! -e /var/lib/gokapi-installer
printf '%s\n' "$(cat gokapi.sh)" | GOKAPI_PORT=12345 bash -s -- install --light
test -x /usr/local/sbin/gk
curl -fsS -o /dev/null http://127.0.0.1:12345/setup
old=$(pid)
bash gokapi.sh install
test "$(pid)" = "$old"
reject flock /run/lock/gokapi-installer.lock bash gokapi.sh update
reject gk purge

# Exercise the installed updater without executing a moving main branch in CI.
mkdir mock
cat >mock/curl <<'EOF'
#!/bin/bash
if [[ ${!#} == https://raw.githubusercontent.com/brian952700/gokapi/main/gokapi.sh ]]; then
  while [[ $1 != -o ]]; do shift; done
  cp /root/gokapi.sh "$2"
  exit
fi
exec /usr/bin/curl "$@"
EOF
chmod +x mock/curl
PATH="/root/mock:$PATH" gk update
test "$(pid)" = "$old"
printf '0\n' | gk menu

# Complete the actual v2.2.4 wizard on a different port, with no published ports.
jq -n '{
  dbtype_sel:0,sqlite_location:"/var/lib/gokapi/data/gokapi.sqlite",
  redis_location:"",redis_prefix:"",redis_user:"",redis_password:"",redis_ssl_sel:false,
  auth_username:"test",auth_pw:"ci-local-test-password",
  oauth_provider:"",oauth_id:"",oauth_secret:"",oauth_recheck_interval:0,
  oauth_admin_user:"",oauth_only_registered_users:false,oauth_restrict_groups:false,
  oauth_allowed_groups:"",oauth_scope_groups:"",auth_header_admin:"",
  auth_headerkey:"",auth_header_only_registered_users:false,
  port:23456,localhost_sel:true,public_name:"CI",url:"http://127.0.0.1:23456/",
  url_redirection:"",ssl_sel:false,logip_sel:false,showfilename_sel:false,
  authentication_sel:0,storage_sel_image:"local",storage_sel:"local",enc_pw:"",encrypt_sel:0
} | to_entries | map({name:.key,value:(.value|tostring)})' |
  curl --fail-with-body -sS --data-binary @- http://127.0.0.1:12345/setup/setupResult
curl --retry-connrefused --retry 5 --retry-delay 1 -fsS -o /dev/null http://127.0.0.1:23456/admin
config=/etc/gokapi/config.json
jq -e '.ChunkSize==16 and .MaxParallelUploads==2 and .MaxMemory==20' "$config"
gk status | grep -F 'http://127.0.0.1:23456/admin'
old=$(pid)
bash gokapi.sh update
test "$old" = "$(pid)"
reject bash gokapi.sh install --light
cp "$config" good.json
jq '.Port=":23457"' good.json >"$config"
reject bash gokapi.sh install
test "$old" = "$(pid)"
cat good.json >"$config"
# Log into this disposable instance and transfer a file larger than a light-mode chunk.
site=http://127.0.0.1:23456
csrf=$(curl -fsS "$site/login" | sed -n 's/.*name="csrf-token" value="\([^"]*\)".*/\1/p')
test -n "$csrf"
curl -fsS -c cookies -o /dev/null --data-urlencode "csrf-token=$csrf" \
  -d 'username=test&password=ci-local-test-password' "$site/login"
token=$(curl -fsS -b cookies -X POST -H 'permission: PERM_UPLOAD' "$site/auth/token" | jq -er .key)
dd if=/dev/urandom of=sample bs=1M count=35 status=none
split -b 16M sample part-
uuid=$(cat /proc/sys/kernel/random/uuid)
size=$(stat -c %s sample)
offset=0
for part in part-*; do
  curl --fail-with-body -sS -b cookies -F "dztotalfilesize=$size" -F "dzchunkbyteoffset=$offset" \
    -F "dzuuid=$uuid" -F "file=@$part" "$site/uploadChunk" | jq -e '.result=="OK"'
  offset=$((offset + $(stat -c %s "$part")))
done
curl --fail-with-body -sS -X POST -H "apikey: $token" -H "uuid: $uuid" -H "filesize: $size" \
  -H 'filename: sample.bin' -H 'allowedDownloads: 3' -H 'expiryDays: 1' "$site/api/chunk/complete" >result
id=$(jq -er .FileInfo.Id result)
test "$(jq -er .FileInfo.UrlDownload result)" = "$site/d?id=$id"
curl -fsS -o /dev/null "$site/d?id=$id"
curl -fsS -o downloaded "$site/downloadFile?id=$id"
cmp sample downloaded
echo 'Verified anonymous download of all 35 MiB'

gk backup
tar -tzf /var/backups/gokapi/*.tar.gz | grep -Fx etc/gokapi/config.json
gk stop
reject bash gokapi.sh install
test "$(pid)" = 0
gk start

# Force the newly staged program to fail without altering the existing unit.
# shellcheck disable=SC2016
sed -e 's/SECONDS + ${1:-30}/SECONDS + ${1:-4}/' -e '/^    chmod 0755 .*stage\/new/a\    cp /usr/bin/false "$stage/new"' gokapi.sh >broken.sh
reject bash broken.sh update --force 2>rollback.log
grep -F "已还原程序和服务文件" rollback.log
systemctl is-active --quiet gokapi
curl -fsS -o /dev/null http://127.0.0.1:23456/admin
gk status

# Simulate an older version record and an upgrade failure before touching user data.
record=/var/lib/gokapi-installer/version
cp "$record" actual-version
echo 2.2.3 >"$record"
old=$(pid)
reject bash gokapi.sh update 2>preflight.log
grep -F 'GOKAPI_BACKUP_CONFIRMED' preflight.log
test "$old" = "$(pid)"
GOKAPI_BACKUP_CONFIRMED=1 reject bash broken.sh update 2>migration.log
grep -F '保持停止' migration.log
test "$(cat "$record")" = 2.2.3
test "$(pid)" = 0
reject systemctl is-enabled --quiet gokapi
cp actual-version "$record"
systemctl enable gokapi
gk start
touch /var/lib/gokapi/data/keep
gk uninstall
test -f /var/lib/gokapi/data/keep
test -s "$config"
test -s /etc/default/gokapi
test ! -e /usr/local/sbin/gk
bash gokapi.sh install
curl -fsS -o /dev/null http://127.0.0.1:23456/admin
curl -fsS -o restored "$site/downloadFile?id=$id"
cmp sample restored
gk purge --yes
test ! -e /var/lib/gokapi
test ! -e /etc/gokapi
test ! -e /var/lib/gokapi-installer

# Migrate an actual previous release without restarting its running process.
bash previous.sh install
old=$(pid)
bash gokapi.sh install
test "$(pid)" = "$old"
test "$(cat /var/lib/gokapi-installer/origin)" = legacy
gk status
gk purge --yes
id gokapi
