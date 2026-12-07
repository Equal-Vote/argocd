#!/usr/bin/env bash

# Creates the GitHub App that applications/renovate runs as, through GitHub's
# App Manifest flow
# (https://docs.github.com/en/apps/sharing-github-apps/registering-a-github-app-from-a-manifest),
# so the app's settings come from this script instead of a hand-filled form.
# Adapted from create_github_app.sh in the devopscoop fluxcd template.
#
# GitHub has no API that creates or installs an app without a person, so two
# clicks remain: "Create GitHub App" on a page this script fills in, and
# "Install" on the app's install page. Everything else is scripted:
#
#   1. A listener on 127.0.0.1 serves a form that posts the app manifest to
#      GitHub's "new app" page, and catches GitHub's redirect back with a
#      one-time code (valid for an hour).
#   2. POST /app-manifests/<code>/conversions trades the code for the App ID
#      and private key. The key goes straight into sops (Azure Key Vault,
#      .sops.yaml) and never touches the disk in plaintext. The client secret
#      and webhook secret it also returns are dropped: Renovate uses neither.
#
# Then it writes:
#
#   secrets/renovate-secrets.enc.yaml  the encrypted private key, as the
#                                      renovate-github-app Secret, added to
#                                      secrets/secret-generator.yaml
#   applications/renovate/values.yaml  GITHUB_APP_ID
#
# Renovate finds the installation by the org's login when it runs, so there's
# no installation ID to record.
#
# Creating an app owned by an organization takes an owner of the organization
# or one of its GitHub App managers.
#
# No git operations: review and commit the result yourself.

# No -x: the private key passes through shell variables.
set -Eeuo pipefail

usage() {
  cat <<EOF >&2

Usage:

  $0 [--owner OWNER] [--name NAME]

Options:

  --owner    GitHub organization that owns the app and that Renovate works
             on. Default: Equal-Vote. If you change it, change GITHUB_ACCOUNT
             in applications/renovate/values.yaml too.
  --name     App name, unique across GitHub, at most 34 characters.
             Default: <owner>-renovate, lowercased.

Needs a browser on this machine for the two clicks, and an az login that can
use the equalvote-argocd Key Vault's sops-key (checked before anything is
created).

EOF
  exit 1
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

owner="Equal-Vote"
name=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --owner) [[ $# -ge 2 ]] || usage; owner=$2; shift 2 ;;
    --name)  [[ $# -ge 2 ]] || usage; name=$2; shift 2 ;;
    *) usage ;;
  esac
done

for cmd in curl jq openssl python3 sops yq; do
  command -v "$cmd" > /dev/null || die "$cmd is not installed."
done

# sops finds .sops.yaml from the working directory.
cd -- "$( dirname -- "${BASH_SOURCE[0]}" )/.."

secret_file="secrets/renovate-secrets.enc.yaml"
generator_file="secrets/secret-generator.yaml"
values_file="applications/renovate/values.yaml"

[[ -n $name ]] || name="$(tr '[:upper:]' '[:lower:]' <<< "$owner")-renovate"
[[ ${#name} -le 34 ]] || die "App name '${name}' is longer than GitHub's 34 characters; pass a shorter --name."
grep -q 'name: GITHUB_APP_ID' "$values_file" || die "No GITHUB_APP_ID in ${values_file}."

# Fail before creating anything if the key can't be encrypted afterwards:
# GitHub shows the private key only once.
printf 'Checking that sops can encrypt with the Key Vault key...\n' >&2
printf 'stringData:\n  check: ok\n' \
  | sops -e --filename-override "$secret_file" --input-type yaml --output-type yaml /dev/stdin > /dev/null \
  || die "sops couldn't encrypt. Run az login with an account that can use the equalvote-argocd Key Vault's sops-key."

api() {
  curl -fsS -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' "$@"
}

owner_json=$(api "https://api.github.com/users/${owner}") || die "GitHub has no user or organization named '${owner}'."
[[ $(jq -r .type <<< "$owner_json") == Organization ]] || die "'${owner}' isn't an organization."
owner_id=$(jq -r .id <<< "$owner_json")
create_url="https://github.com/organizations/${owner}/settings/apps/new"

# Private, so only the owning org can install it. From
# https://docs.renovatebot.com/modules/platform/github/#running-as-a-github-app
# The manifest's names differ from the settings UI's: statuses is "Commit
# statuses", vulnerability_alerts is "Dependabot alerts".
permissions='{
  "checks": "write", "statuses": "write", "contents": "write",
  "issues": "write", "pull_requests": "write", "workflows": "write",
  "administration": "read", "vulnerability_alerts": "read",
  "metadata": "read", "members": "read"
}'

# redirect_url is filled in by the listener once it has a port.
manifest=$(jq -n \
  --arg name "$name" \
  --arg url "https://docs.renovatebot.com/" \
  --argjson permissions "$permissions" \
  '{
    name: $name,
    url: $url,
    hook_attributes: {url: $url, active: false},
    public: false,
    request_oauth_on_install: false,
    default_permissions: $permissions,
    default_events: []
  }')

state=$(openssl rand -hex 16)

# Serves the auto-submitting manifest form on / and waits for GitHub's
# redirect to /callback, then prints the code. Gives up after 15 minutes.
listener=$(cat <<'PY'
import html, http.server, json, sys, time, urllib.parse, webbrowser

manifest, create_url, state = json.loads(sys.argv[1]), sys.argv[2], sys.argv[3]
code = None

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        global code
        url = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(url.query)
        if url.path == "/":
            action = create_url + "?" + urllib.parse.urlencode({"state": state})
            self.reply(200,
                '<!doctype html><title>Create GitHub App</title>'
                f'<form id="f" method="post" action="{html.escape(action)}">'
                f'<input type="hidden" name="manifest" value="{html.escape(json.dumps(manifest))}">'
                '<button>Continue to GitHub</button></form>'
                '<script>document.getElementById("f").submit()</script>')
        elif url.path == "/callback" and query.get("state") == [state] and "code" in query:
            code = query["code"][0]
            self.reply(200, "<!doctype html><title>Done</title>"
                "<p>GitHub App created. Close this tab and return to the terminal.</p>")
        else:
            self.reply(404, "Not found")

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
server.timeout = 5
start = f"http://127.0.0.1:{server.server_port}/"
manifest["redirect_url"] = start + "callback"
print(f"Opening {start} -- open it yourself if no browser appears.", file=sys.stderr)
webbrowser.open(start)
deadline = time.monotonic() + 900
while code is None and time.monotonic() < deadline:
    server.handle_request()
if code is None:
    sys.exit("Timed out waiting for GitHub to redirect back.")
print(code)
PY
)

printf 'Creating GitHub App "%s" owned by %s.\n' "$name" "$owner" >&2
printf 'Click "Create GitHub App" on the GitHub page that opens.\n' >&2
code=$(python3 -I -c "$listener" "$manifest" "$create_url" "$state")

# The response holds the private key: keep it in variables, never on disk.
conversion=$(api -X POST "https://api.github.com/app-manifests/${code}/conversions") \
  || die "GitHub refused the manifest code (they expire after an hour)."
app_id=$(jq -r .id <<< "$conversion")
html_url=$(jq -r .html_url <<< "$conversion")
pem=$(jq -r .pem <<< "$conversion")
unset conversion
printf 'Created %s (App ID %s).\n' "$html_url" "$app_id" >&2

# Store the key before anything else can fail: GitHub never shows it again.
PEM=$pem yq -n '
  .apiVersion = "v1" |
  .kind = "Secret" |
  .metadata.name = "renovate-github-app" |
  .metadata.namespace = "renovate" |
  .type = "Opaque" |
  .stringData."private-key" = strenv(PEM)' \
  | sops -e --filename-override "$secret_file" --input-type yaml --output-type yaml /dev/stdin \
  > "${secret_file}.new"
mv "${secret_file}.new" "$secret_file"
unset pem
printf 'Wrote %s.\n' "$secret_file" >&2

yq -i '.files = (.files + ["./renovate-secrets.enc.yaml"] | unique) | .files[] style="double"' "$generator_file"
# Replaces the value on the line after "name: GITHUB_APP_ID", keeping the
# file's comments and layout.
sed -i.bak "/name: GITHUB_APP_ID/{n;s/value: .*/value: \"${app_id}\"/;}" "$values_file"
rm "${values_file}.bak"
printf 'Added it to %s and set GITHUB_APP_ID in %s.\n' "$generator_file" "$values_file" >&2

install_url="${html_url}/installations/new/permissions?target_id=${owner_id}"
printf '\nNow install it on %s: pick the repos Renovate should manage (or All\n' "$owner" >&2
printf 'repositories), and click Install.\n' >&2
printf 'Opening %s -- open it yourself if no browser appears.\n' "$install_url" >&2
python3 -I -c 'import sys, webbrowser; webbrowser.open(sys.argv[1])' "$install_url" || true

printf "\nReview with git status and git diff, then commit.\n" >&2
