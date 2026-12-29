#!/bin/bash
# Tests for user recreation in restore: rejected email addresses and the existence
# check behind a 422/409, driven through entrypoint.sh with stubbed tools.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENTRY="${ENTRYPOINT:-$ROOT/entrypoint.sh}"
GTOKEN="dummy-gitea-token-do-not-leak"
PASS=0
FAILN=0

ok() { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAILN=$((FAILN + 1)); echo "  FAIL $1"; }
expect() {
  local d="$1"
  shift
  if "$@"; then ok "$d"; else bad "$d"; fi
}

clean_tmp() { rm -rf /tmp/gitea-backup.tar.gz /tmp/repos /tmp/meta; }

# new_env <users.json content>
new_env() {
  clean_tmp
  WORK=$(mktemp -d)
  STUBS="$WORK/bin"
  mkdir -p "$STUBS" "$WORK/fx/repos/oscadmin/app.git" "$WORK/fx/repos/acme/tool.git" "$WORK/fx/meta"
  export STUB_LOG="$WORK/log" STUB_USERS="$WORK/users"
  : > "$STUB_LOG"
  : > "$STUB_USERS"
  printf '%s\n' "$1" > "$WORK/fx/meta/users.json"
  tar -czf "$WORK/fixture.tar.gz" -C "$WORK/fx" repos meta
  export MC_FIXTURE="$WORK/fixture.tar.gz"
  # EXISTING: users the target has. CREATE_MAP: "user=code ..." forces a create answer.
  export EXISTING="" CREATE_MAP="" LOOKUP_FAIL="" NO_READ_USER=0

  cat > "$STUBS/mc" <<'STUB'
#!/bin/bash
case "$1" in
  cp) case "$2" in s3store/*) cp "$MC_FIXTURE" "$3" ;; esac ;;
esac
exit 0
STUB
  # curl: logs "METHOD URL" and each user create body. Like Gitea 1.25, a user
  # create answers 422 to an address without a dot in the domain. A repo create
  # for a user that neither exists nor was created answers 404.
  cat > "$STUBS/curl" <<'STUB'
#!/bin/bash
method=GET; url=""; wflag=0; data=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift ;;
    -d) data="$2"; shift ;;
    -w) wflag=1; shift ;;
    http*) url="$1" ;;
  esac
  shift
done
echo "$method $url" >> "$STUB_LOG"
has_user() {
  case " $EXISTING " in *" $1 "*) return 0 ;; esac
  grep -qxF -- "$1" "$STUB_USERS"
}
code=201
case "$method $url" in
  # needs the read:user scope
  "GET "*/api/v1/users/*)
    if [ "$NO_READ_USER" = 1 ]; then code=403
    else has_user "${url##*/}" && code=200 || code=404
    fi ;;
  # needs the admin scope only
  "GET "*/api/v1/admin/users/*/orgs)
    name="${url%/orgs}"; name="${name##*/}"
    [ "$name" = "$LOOKUP_FAIL" ] && { printf '000'; exit 7; }
    has_user "$name" && code=200 || code=404 ;;
  "GET "*/api/v1/orgs/acme) code=200 ;;
  "GET "*/api/v1/orgs/*) code=404 ;;
  "GET "*/api/v1/repos/*) code=404 ;;
  "POST "*/api/v1/admin/users)
    name=$(printf '%s' "$data" | jq -r .username)
    email=$(printf '%s' "$data" | jq -r .email)
    echo "CREATE $name $email" >> "$STUB_LOG"
    if has_user "$name"; then code=422
    elif [[ "$email" != *@*.* ]]; then code=422
    fi
    for kv in $CREATE_MAP; do [ "${kv%%=*}" = "$name" ] && code="${kv#*=}"; done
    [ "$code" = 201 ] && echo "$name" >> "$STUB_USERS" ;;
  "POST "*/api/v1/admin/users/*/repos)
    owner="${url%/repos}"; owner="${owner##*/}"
    has_user "$owner" || code=404 ;;
esac
[ "$wflag" = 1 ] && printf '%s' "$code"
exit 0
STUB
  cat > "$STUBS/git" <<'STUB'
#!/bin/bash
echo "git $*" >> "$STUB_LOG"
exit 0
STUB
  printf '#!/bin/bash\nexit 0\n' > "$STUBS/sleep"
  chmod +x "$STUBS"/*

  export PATH="$STUBS:$PATH"
  export GITEA_URL=https://gitea.example.test GITEA_TOKEN="$GTOKEN"
  export S3_ENDPOINT=https://s3.example.test S3_ACCESS_KEY=a S3_SECRET_KEY=b
  export S3_BUCKET=backups S3_OBJECT_KEY=gitea/key.tar.gz
  export S3_READY_INTERVAL_SECONDS=1
  unset ENCRYPTION_KEY RESTORE_OVERWRITE_EXISTING
}

run_restore() {
  OUT=$(OPERATION=restore bash "$ENTRY" 2>&1)
  RC=$?
  clean_tmp
}

has() { printf '%s' "$OUT" | grep -qF -- "$1"; }
lacks() { ! has "$1"; }
logged() { grep -qF -- "$1" "$STUB_LOG"; }
not_logged() { ! logged "$1"; }
rc_is() { [ "$RC" -eq "$1" ]; }
rc_nonzero() { [ "$RC" -ne 0 ]; }
last_is() { [ "$(printf '%s' "$OUT" | tail -n 1)" = "$1" ]; }
sent() { grep -qxF -- "CREATE $1 $2" "$STUB_LOG"; }
lines_is() { [ "$(printf '%s\n' "$OUT" | grep -c -- "$1")" -eq "$2" ]; }
push_count_is() { [ "$(grep -cF -- 'push --mirror' "$STUB_LOG" || true)" -eq "$1" ]; }

echo "U1 oscadmin@localhost restores into a target without oscadmin"
new_env '[{"login":"oscadmin","email":"oscadmin@localhost","full_name":""}]'
run_restore
expect "exit 0" rc_is 0
expect "replaced address sent" sent oscadmin oscadmin@osaas.local
expect "one WARN naming the user" lines_is '^WARN:.*user oscadmin ' 1
expect "repo created for oscadmin" logged 'POST https://gitea.example.test/api/v1/admin/users/oscadmin/repos'
expect "repo pushed under oscadmin" logged '/oscadmin/app.git'
expect "all pushed" push_count_is 2
expect "Restore completed last" last_is "Restore completed"

echo "U2 other users: no dot after the @, and no @ at all"
new_env '[{"login":"oscadmin","email":"oscadmin@example.test"},
 {"login":"dev","email":"dev@intranet"},
 {"login":"first.last","email":"first.last"}]'
run_restore
expect "exit 0" rc_is 0
expect "dev replaced" sent dev dev@osaas.local
expect "no-@ replaced" sent first.last first.last@osaas.local
expect "one WARN for dev" lines_is '^WARN:.*user dev ' 1
expect "one WARN for first.last" lines_is '^WARN:.*user first\.last ' 1
expect "two WARN lines in total" lines_is '^WARN: the email address' 2

echo "U3 an address with a dot in the domain is sent unchanged"
new_env '[{"login":"alice","email":"alice+x@mail.example.test"}]'
EXISTING="oscadmin"; run_restore
expect "exit 0" rc_is 0
expect "unchanged" sent alice alice+x@mail.example.test
expect "no WARN" lines_is '^WARN: the email address' 0

echo "U4 existing users are skipped (oscadmin, 422, 409)"
new_env '[{"login":"oscadmin","email":"oscadmin@localhost"},
 {"login":"alice","email":"alice@example.test"},
 {"login":"bob","email":"bob@example.test"}]'
EXISTING="oscadmin alice bob"; CREATE_MAP="bob=409"; run_restore
expect "exit 0" rc_is 0
expect "oscadmin skipped" has "Skipping built-in user: oscadmin"
expect "oscadmin not created" not_logged 'CREATE oscadmin'
expect "422 user skipped" has "User alice already exists, skipping"
expect "409 user skipped" has "User bob already exists, skipping"
expect "no ERROR" lines_is '^ERROR:' 0
expect "Restore completed last" last_is "Restore completed"

echo "U7 admin token without read:user: existing users are still skipped"
new_env '[{"login":"oscadmin","email":"oscadmin@localhost"},
 {"login":"alice","email":"alice@example.test"}]'
EXISTING="oscadmin alice"; NO_READ_USER=1; run_restore
expect "exit 0" rc_is 0
expect "oscadmin skipped" has "User oscadmin already exists, skipping"
expect "alice skipped" has "User alice already exists, skipping"
expect "no ERROR" lines_is '^ERROR:' 0
expect "Restore completed last" last_is "Restore completed"

for code in 422 409; do
  echo "U5 create answers ${code} for a user the target does not have"
  new_env '[{"login":"oscadmin","email":"oscadmin@example.test"},
 {"login":"alice","email":"alice@example.test"},
 {"login":"bob","email":"bob@example.test"}]'
  CREATE_MAP="alice=${code}"; run_restore
  expect "non-zero exit" rc_nonzero
  expect "one user ERROR line" lines_is '^ERROR:.*alice' 1
  expect "ERROR names user and code" has "ERROR: Failed to create user alice (HTTP ${code})"
  expect "not reported as existing" lacks "User alice already exists"
  expect "remaining user created" sent bob bob@example.test
  expect "repos restored" push_count_is 2
  expect "no Restore completed" lacks "Restore completed"
done

echo "U6 connection failure during the existence check: ERR trap"
new_env '[{"login":"alice","email":"alice@example.test"}]'
CREATE_MAP="alice=422"; LOOKUP_FAIL=alice; run_restore
expect "exit status of curl" rc_is 7
expect "trap line" has "ERROR: restore failed during users"
expect "one ERROR line" lines_is '^ERROR:' 1

clean_tmp
echo
echo "passed=$PASS failed=$FAILN"
[ "$FAILN" -eq 0 ]
