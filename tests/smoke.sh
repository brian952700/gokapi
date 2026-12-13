#!/usr/bin/env bash
set -Eeuo pipefail
trap 'echo "Smoke test failed at line $LINENO" >&2' ERR
pid() { systemctl show -p MainPID --value gokapi; }
reject() {
  if "$@"; then echo "Unexpected success: $*" >&2; exit 1; fi
}

touch /usr/local/bin/gokapi
reject bash gokapi.sh purge --yes
test -f /usr/local/bin/gokapi
rm /usr/local/bin/gokapi
GOKAPI_PORT=12345 bash -s -- install --light <gokapi.sh
test -x /usr/local/sbin/gk
curl -fsS -o /dev/null http://127.0.0.1:12345/setup
old=$(pid)
bash gokapi.sh install
test "$(pid)" = "$old"
reject flock /run/lock/gokapi-installer.lock bash gokapi.sh update
reject gk purge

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
gk backup
tar -tzf /var/backups/gokapi/*.tar.gz | grep -Fx etc/gokapi/config.json
gk stop
reject bash gokapi.sh install
test "$(pid)" = 0
gk start

# Force the newly staged program to fail without altering the existing unit.
# shellcheck disable=SC2016
sed '/^    chmod 0755 .*stage\/new/a\    cp /usr/bin/false "$stage/new"' gokapi.sh >broken.sh
reject bash broken.sh update --force
systemctl is-active --quiet gokapi
curl -fsS -o /dev/null http://127.0.0.1:23456/admin
gk status
touch /var/lib/gokapi/data/keep
gk uninstall
test -f /var/lib/gokapi/data/keep
test -s "$config"
test -s /etc/default/gokapi
test ! -e /usr/local/sbin/gk
bash gokapi.sh install
curl -fsS -o /dev/null http://127.0.0.1:23456/admin
gk purge --yes
test ! -e /var/lib/gokapi
test ! -e /etc/gokapi
test ! -e /var/lib/gokapi-installer
