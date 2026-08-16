#!/usr/bin/env bash
# ABOUTME: End-to-end test driving the running stack over real TLS with curl.
# ABOUTME: Proves the deployed shape works -- Caddy, certificates, cookies, absolute URLs.

set -uo pipefail

API="https://api.crescendoaba.com"
APP="https://www.crescendoaba.com"
JAR="${TMPDIR:-/tmp}/crescendo-e2e-cookies"
PASS=0
FAIL=0

rm -f "$JAR"

# The certificate is always verified -- there is no -k in this file, because a
# suite that skips verification stops being evidence that TLS works.
#
# What varies is where the trust anchor comes from. With bin/setup-local-domain
# run, the hosts entries and the system keychain supply both and TRUST_OPTS stays
# empty: that is the real thing, exactly as a browser on this machine sees it.
# Without it, we resolve the names ourselves and verify against Caddy's CA pulled
# from the container. Slightly weaker, so it says so.
TRUST_OPTS=()
if ! curl -sS -o /dev/null "${API}/health/live" 2>/dev/null; then
	CA=/tmp/crescendo-caddy-root.crt
	docker compose cp caddy:/data/caddy/pki/authorities/local/root.crt "$CA" >/dev/null 2>&1 \
		|| { echo "cannot reach ${API} and cannot read Caddy's CA -- is the stack up?" >&2; exit 1; }
	TRUST_OPTS=(--cacert "$CA"
		--resolve "api.crescendoaba.com:443:127.0.0.1"
		--resolve "www.crescendoaba.com:443:127.0.0.1")
	printf ' \033[33mnote\033[0m verifying against Caddy'"'"'s CA directly; run bin/setup-local-domain\n'
	printf '      to exercise the system trust store instead\n\n'
fi

# macOS ships bash 3.2, where "${array[@]}" on an EMPTY array is an unbound
# variable under `set -u`. TRUST_OPTS is empty on exactly the path we most want
# to work. The ${a[@]+"${a[@]}"} form expands to nothing instead of erroring.
curl_opts() { printf '%s\n' ${TRUST_OPTS[@]+"${TRUST_OPTS[@]}"}; }

# The cookie jar is what makes this an authenticated session rather than a
# sequence of unrelated requests, and it is the same mechanism a browser uses.
req() {
	local method="$1" path="$2"
	shift 2
	curl -sS ${TRUST_OPTS[@]+"${TRUST_OPTS[@]}"} -c "$JAR" -b "$JAR" \
		-X "$method" -D /tmp/e2e-headers -o /tmp/e2e-body -w '%{http_code}' "${API}${path}" "$@"
}

# Same, without the jar, for asserting that a route refuses anonymous callers.
anon() {
	local method="$1" path="$2"
	shift 2
	curl -sS ${TRUST_OPTS[@]+"${TRUST_OPTS[@]}"} \
		-X "$method" -D /tmp/e2e-headers -o /tmp/e2e-body -w '%{http_code}' "${API}${path}" "$@"
}

header() {
	# Header names are case-insensitive on the wire; normalize before matching.
	tr -d '\r' < /tmp/e2e-headers | grep -i "^$1:" | head -1 | cut -d' ' -f2-
}

body() { cat /tmp/e2e-body; }

# A tiny JSON field reader. Ruby is not on the host, and adding a jq dependency
# for a handful of lookups is not worth it.
field() { python3 -c "import json,sys;d=json.load(open('/tmp/e2e-body'));print(d$1)" 2>/dev/null; }

check() {
	local label="$1" expected="$2" actual="$3"
	if [ "$expected" = "$actual" ]; then
		printf '   \033[32mok\033[0m   %s\n' "$label"
		PASS=$((PASS + 1))
	else
		printf '   \033[31mFAIL\033[0m %s\n        expected: %s\n        actual:   %s\n' "$label" "$expected" "$actual"
		FAIL=$((FAIL + 1))
	fi
}

contains() {
	local label="$1" needle="$2" haystack="$3"
	case "$haystack" in
		*"$needle"*)
			printf '   \033[32mok\033[0m   %s\n' "$label"
			PASS=$((PASS + 1)) ;;
		*)
			printf '   \033[31mFAIL\033[0m %s\n        expected to contain: %s\n        actual: %s\n' "$label" "$needle" "$haystack"
			FAIL=$((FAIL + 1)) ;;
	esac
}

lacks() {
	local label="$1" needle="$2" haystack="$3"
	case "$haystack" in
		*"$needle"*)
			printf '   \033[31mFAIL\033[0m %s\n        must not contain: %s\n' "$label" "$needle"
			FAIL=$((FAIL + 1)) ;;
		*)
			printf '   \033[32mok\033[0m   %s\n' "$label"
			PASS=$((PASS + 1)) ;;
	esac
}

echo " TLS, hostnames and discovery"

code=$(anon GET /health/live)
check "GET /health/live over verified TLS" "200" "$code"
check "liveness reports pass" "pass" "$(field "['status']")"

code=$(anon GET /health/ready)
check "GET /health/ready" "200" "$code"
check "duckdb check passes" "pass" "$(field "['checks']['duckdb']['status']")"
check "redis check passes" "pass" "$(field "['checks']['redis']['status']")"

# The web app answers on its own hostname, and the API answers under that same
# origin. That shared origin is what lets the session cookie work without CORS.
app_code=$(curl -sS ${TRUST_OPTS[@]+"${TRUST_OPTS[@]}"} -o /dev/null -w '%{http_code}' "${APP}/")
check "the app is served at www" "200" "$app_code"
api_via_app=$(curl -sS ${TRUST_OPTS[@]+"${TRUST_OPTS[@]}"} -o /dev/null -w '%{http_code}' "${APP}/health/live")
check "the API is reachable on the app's origin" "200" "$api_via_app"
redirect=$(curl -sS ${TRUST_OPTS[@]+"${TRUST_OPTS[@]}"} -o /dev/null -w '%{redirect_url}' "${API}/")
check "the API host points browsers at the app" "${APP}/" "$redirect"

code=$(anon GET /.well-known/api-catalog)
check "GET /.well-known/api-catalog" "200" "$code"
contains "catalog is a linkset" "application/linkset+json" "$(header content-type)"
contains "catalog carries the RFC 9727 profile" "rfc9727" "$(header content-type)"

code=$(anon GET /openapi.json)
check "GET /openapi.json" "200" "$code"
check "openapi version" "3.1.0" "$(field "['openapi']")"

echo
echo " authentication"

# Nothing readable without a session. This is the finding the whole auth layer
# exists to close.
code=$(anon GET /v1/clinics)
check "the collection refuses an anonymous caller" "401" "$code"
contains "and says so as a problem document" "application/problem+json" "$(header content-type)"

code=$(anon GET /v1/me)
check "/v1/me refuses an anonymous caller" "401" "$code"

# Every failure reads identically, so response bodies cannot be used to work out
# who has an account here.
code=$(anon POST /v1/auth/session -H 'Content-Type: application/json' \
	-d '{"email":"coordinator@crescendoaba.example","password":"wrong"}')
check "a wrong password is refused" "401" "$code"
wrong_password_body="$(body)"

code=$(anon POST /v1/auth/session -H 'Content-Type: application/json' \
	-d '{"email":"nobody-at-all@crescendoaba.example","password":"wrong"}')
check "an unknown account is refused" "401" "$code"
check "both failures read identically" "$wrong_password_body" "$(body)"

code=$(req POST /v1/auth/session -H 'Content-Type: application/json' \
	-d '{"email":"administrator@crescendoaba.example","password":"development-only-password"}')
check "valid credentials start a session" "201" "$code"
check "the response names the role" "administrator" "$(field "['role']")"
lacks "the response carries no password material" "scrypt" "$(body)"

cookie_line="$(grep -i crescendo_session "$JAR" 2>/dev/null || true)"
contains "the session cookie was stored" "crescendo_session" "$cookie_line"
# Column 7 of a Netscape cookie jar is the value; column 4 is the secure flag.
secure_flag="$(printf '%s' "$cookie_line" | awk '{print $4}')"
check "the cookie is marked secure" "TRUE" "$secure_flag"
# curl records httpOnly cookies with a #HttpOnly_ prefix on the domain column.
contains "the cookie is httpOnly" "#HttpOnly_" "$cookie_line"

code=$(req GET /v1/me)
check "the session identifies the user" "200" "$code"
check "capabilities travel with the user" "True" "$(field "['capabilities']['can_delete_clinics']")"

echo
echo " authorization"

code=$(req GET /v1/clinics?limit=2)
check "an authenticated read succeeds" "200" "$code"
check "page respects limit" "2" "$(field "['data'].__len__()")"

link=$(header link)
contains "collection advertises a next link" 'rel="next"' "$link"
contains "next link is absolute on the API host" "https://api.crescendoaba.com/v1/clinics" "$link"
lacks "authenticated responses are not publicly cacheable" "public" "$(header cache-control)"

next_url=$(printf '%s' "$link" | tr ',' '\n' | grep 'rel="next"' | sed -e 's/.*<//' -e 's/>.*//')
if [ -n "$next_url" ]; then
	code=$(curl -sS ${TRUST_OPTS[@]+"${TRUST_OPTS[@]}"} -c "$JAR" -b "$JAR" \
		-o /tmp/e2e-body -w '%{http_code}' "$next_url")
	check "following the next link works" "200" "$code"
fi

echo
echo " clinic lifecycle"

payload='{"name":"E2E Test Clinic","status":"open","capacity":24,"time_zone":"America/Chicago",
"addr_line1":"900 Congress Ave","addr_locality":"Austin","addr_region":"TX",
"addr_postal_code":"78701","phone":"+15125550188","opened_on":"2024-01-15"}'

# Unique per run, which is also how a real client uses the header: one key per
# logical operation. A fixed key would be honored for a day, so the next run
# would replay this run's response for a clinic it has since deleted.
KEY="e2e-lifecycle-$$-$(date +%s)"

code=$(req POST /v1/clinics -H 'Content-Type: application/json' -H "Idempotency-Key: ${KEY}" -d "$payload")
check "POST /v1/clinics" "201" "$code"
ID=$(field "['id']")
LOCATION=$(header location)
ETAG=$(header etag)
check "Location is absolute on the API host" "${API}/v1/clinics/${ID}" "$LOCATION"
check "new resource starts at version 1" '"1"' "$ETAG"

code=$(req POST /v1/clinics -H 'Content-Type: application/json' -H "Idempotency-Key: ${KEY}" -d "$payload")
check "repeated Idempotency-Key replays" "201" "$code"
check "replay returns the original id" "$ID" "$(field "['id']")"

code=$(req POST /v1/clinics -H 'Content-Type: application/json' -H "Idempotency-Key: ${KEY}" \
	-d "$(printf '%s' "$payload" | sed 's/E2E Test Clinic/Something Else/')")
check "same key with a different payload is 422" "422" "$code"

code=$(req GET "/v1/clinics/${ID}")
check "GET the created clinic" "200" "$code"
check "ETag round-trips" "$ETAG" "$(header etag)"

code=$(req GET "/v1/clinics/${ID}" -H "If-None-Match: ${ETAG}")
check "conditional GET returns 304" "304" "$code"

code=$(req PATCH "/v1/clinics/${ID}" -H 'Content-Type: application/merge-patch+json' -d '{"capacity":36}')
check "PATCH without If-Match is 428" "428" "$code"

code=$(req PATCH "/v1/clinics/${ID}" -H 'Content-Type: application/merge-patch+json' \
	-H 'If-Match: "99"' -d '{"capacity":36}')
check "PATCH with a stale If-Match is 412" "412" "$code"

code=$(req PATCH "/v1/clinics/${ID}" -H 'Content-Type: application/merge-patch+json' \
	-H "If-Match: ${ETAG}" -d '{"capacity":36}')
check "PATCH with a current If-Match succeeds" "200" "$code"
check "capacity updated" "36" "$(field "['capacity']")"
check "version bumped" "2" "$(field "['version']")"
NEW_ETAG=$(header etag)

# The lost-update case the whole mechanism exists for.
code=$(req PATCH "/v1/clinics/${ID}" -H 'Content-Type: application/merge-patch+json' \
	-H "If-Match: ${ETAG}" -d '{"capacity":48}')
check "reusing the superseded ETag is 412" "412" "$code"

code=$(req DELETE "/v1/clinics/${ID}")
check "DELETE without If-Match is 428" "428" "$code"

code=$(req DELETE "/v1/clinics/${ID}" -H "If-Match: ${NEW_ETAG}")
check "DELETE with a current If-Match" "204" "$code"

code=$(req GET "/v1/clinics/${ID}")
check "the clinic is gone" "404" "$code"

echo
echo " the organization hierarchy"

# The tree is seeded, so the ids come from the API rather than being written
# down here -- a hard-coded id would pass against one seeded database and fail
# against every other one.
req GET "/v1/org-units?type=market" >/dev/null
MARKET=$(field "['data'][0]['id']")
MARKET_NAME=$(field "['data'][0]['name']")
MARKET2=$(field "['data'][1]['id']")
req GET "/v1/org-units?type=area" >/dev/null
AREA=$(field "['data'][0]['id']")

code=$(req POST /v1/clinics -H 'Content-Type: application/json' \
	-H "Idempotency-Key: e2e-org-$$-$(date +%s)" -d "$payload")
check "POST /v1/clinics for the hierarchy walk" "201" "$code"
ORG_ID=$(field "['id']")
ORG_ETAG=$(header etag)
check "a new clinic starts unplaced" "None" "$(field "['org_unit_id']")"

move="{\"org_unit_id\":\"${MARKET}\"}"

code=$(req POST "/v1/clinics/${ORG_ID}/move" -H 'Content-Type: application/json' -d "$move")
check "a move without If-Match is 428" "428" "$code"

# An area is an ancestor of markets that can hold clinics, and cannot hold one
# itself. Refused by the level's own rule, not by a hard-coded depth.
code=$(req POST "/v1/clinics/${ORG_ID}/move" -H 'Content-Type: application/json' \
	-H "If-Match: ${ORG_ETAG}" -d "{\"org_unit_id\":\"${AREA}\"}")
check "a clinic cannot hang off an area" "422" "$code"

code=$(req POST "/v1/clinics/${ORG_ID}/move" -H 'Content-Type: application/json' \
	-H "If-Match: ${ORG_ETAG}" -d "$move")
check "the move succeeds" "200" "$code"
check "the clinic is in the market" "$MARKET" "$(field "['org_unit_id']")"
check "the move bumped the version" "2" "$(field "['version']")"
MOVED_ETAG=$(header etag)
check "the entity tag moved with it" '"2"' "$MOVED_ETAG"

# The stale tag is the point: a client that read the clinic before the move is
# holding a view in which it belonged to somebody else.
code=$(req PATCH "/v1/clinics/${ORG_ID}" -H 'Content-Type: application/merge-patch+json' \
	-H "If-Match: ${ORG_ETAG}" -d '{"capacity":30}')
check "the pre-move tag is refused" "412" "$code"

# org_unit_id is a cache of the placement record and the move route is its only
# writer, so an ordinary update that carries it is an error rather than a hint.
code=$(req PATCH "/v1/clinics/${ORG_ID}" -H 'Content-Type: application/merge-patch+json' \
	-H "If-Match: ${MOVED_ETAG}" -d "{\"org_unit_id\":\"${MARKET2}\"}")
check "a patch cannot reassign the clinic" "422" "$code"
contains "and says which member is at fault" "/org_unit_id" "$(body)"

code=$(req GET "/v1/clinics/${ORG_ID}/placements")
check "GET the placement history" "200" "$code"
check "one placement so far" "1" "$(field "['data'].__len__()")"
check "it is open" "None" "$(field "['data'][0]['effective_to']")"

# The filter reaches through the tree: an area holds no clinics directly, so a
# filter matching only direct children would answer none.
code=$(req GET "/v1/clinics?org_unit=${MARKET}&limit=100")
check "filtering by market" "200" "$code"
contains "finds the clinic just placed" "$ORG_ID" "$(body)"

code=$(req GET "/v1/clinics?org_unit=${AREA}&limit=100")
check "filtering by area reaches its markets" "200" "$code"

code=$(req GET "/v1/clinics?org_unit=01a00000-0000-7000-8000-00000000dead")
check "an unknown unit is a bad request, not an empty page" "400" "$code"

# Deleting takes the placement history with it. Nothing else can reach those
# rows once the clinic is gone.
code=$(req DELETE "/v1/clinics/${ORG_ID}" -H "If-Match: ${MOVED_ETAG}")
check "DELETE the placed clinic" "204" "$code"
code=$(req GET "/v1/clinics/${ORG_ID}/placements")
check "its placement history went with it" "404" "$code"

echo
echo " role separation"

# A second jar, so the viewer's session cannot be confused with the
# administrator's above.
VIEWER_JAR="${TMPDIR:-/tmp}/crescendo-e2e-viewer"
rm -f "$VIEWER_JAR"
curl -sS ${TRUST_OPTS[@]+"${TRUST_OPTS[@]}"} -c "$VIEWER_JAR" -o /dev/null \
	-X POST -H 'Content-Type: application/json' \
	-d '{"email":"viewer@crescendoaba.example","password":"development-only-password"}' \
	"${API}/v1/auth/session"

code=$(curl -sS ${TRUST_OPTS[@]+"${TRUST_OPTS[@]}"} -b "$VIEWER_JAR" \
	-o /tmp/e2e-body -w '%{http_code}' "${API}/v1/clinics")
check "a viewer can read" "200" "$code"

code=$(curl -sS ${TRUST_OPTS[@]+"${TRUST_OPTS[@]}"} -b "$VIEWER_JAR" \
	-o /tmp/e2e-body -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
	-d "$payload" "${API}/v1/clinics")
check "a viewer cannot write" "403" "$code"

echo
echo " sign out"

code=$(req DELETE /v1/auth/session)
check "sign out succeeds" "204" "$code"

code=$(req GET /v1/me)
check "the session is dead server-side" "401" "$code"

echo
echo " error handling"

code=$(anon GET /v1/clinics/not-a-real-id)
check "an anonymous member read is refused before it is resolved" "401" "$code"

rm -f "$JAR" "$VIEWER_JAR"

echo
if [ "$FAIL" -gt 0 ]; then
	printf '\033[31m%d passed, %d failed\033[0m\n' "$PASS" "$FAIL"
	exit 1
fi
printf '\033[32m%d passed\033[0m\n' "$PASS"
