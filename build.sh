# build command format is
# bash build.sh

set -e
#The above command is to fail build if any one of the below build steps fail

rm -rf to-deploy
mkdir to-deploy

#UI Build
cd ui
rm -rf build
rm -rf node_modules
npm install
npm run build

cd rte
npm install
npm run build
cd ..
zip -r ui.zip build/
mv ui.zip ../to-deploy
cd ..

# gitguardian-artifact-scan (IS-7341) v3
# Scan the deploy artifact(s) for secrets before they leave the build. Blocking: a finding fails the build,
# and so does a scan that could not complete (network/auth) - an unscanned artifact never ships.
# Key: GITGUARDIAN_API_KEY from the environment (local runs) or, in CodeBuild, read from SSM Parameter Store
# right here - just before the scan - so it is not visible to the npm install / lifecycle steps above.
# ggshield is pinned to the version this block was proven with; bump GG_VERSION deliberately.
GG_VERSION="1.57.0"
command -v ggshield >/dev/null 2>&1 || python3 -m pip install --quiet --disable-pip-version-check "ggshield==${GG_VERSION}"
# NOTE: tested via ${VAR:+x} on purpose - build.sh may run under `set -x`, and "$VAR" would echo the key into the build log.
if [ -z "${GITGUARDIAN_API_KEY:+x}" ] && command -v aws >/dev/null 2>&1; then
  GITGUARDIAN_API_KEY="$(aws ssm get-parameter --name "${GG_SSM_PARAM:-/gitguardian/api-key}" --with-decryption --query Parameter.Value --output text 2>/dev/null)" || GITGUARDIAN_API_KEY=""
  export GITGUARDIAN_API_KEY
fi
if [ -z "${GITGUARDIAN_API_KEY:+x}" ]; then echo "ERROR: no GitGuardian API key (env GITGUARDIAN_API_KEY or SSM ${GG_SSM_PARAM:-/gitguardian/api-key}) - refusing to ship an unscanned artifact" >&2; exit 1; fi
GG_TMP=$(mktemp -d); trap 'rm -rf "$GG_TMP"' EXIT
# one directory per zip: two zips that share a path (api.zip + consumer-api.zip both with index.js) must both be scanned
for a in to-deploy/*.zip; do d="$GG_TMP/$(basename "$a" .zip)"; mkdir -p "$d"; unzip -q -o "$a" -d "$d"; done
# ggshield skips any single file over the account's per-document limit (10 MB on our plan; large app bundles!).
# Oversized files are cut into 9 MB parts that OVERLAP by 64 KB, so a secret on a cut boundary is still whole in one part.
GG_CHUNK=$((9*1024*1024)); GG_OVERLAP=65536
find "$GG_TMP" -type f -size +"${GG_CHUNK}"c -print0 | while IFS= read -r -d '' f; do
  sz=$(wc -c <"$f"); off=0; i=0
  while [ "$off" -lt "$sz" ]; do
    tail -c +$((off+1)) "$f" | head -c "$GG_CHUNK" > "$f.ggpart_$i" || exit 1
    off=$((off + GG_CHUNK - GG_OVERLAP)); i=$((i+1))
  done
  rm -f "$f"
done || { echo "ERROR: could not split oversized files for scanning - build blocked" >&2; exit 1; }
GG_RC=0; ggshield secret scan path --recursive --yes "$GG_TMP" || GG_RC=$?
if [ "$GG_RC" -eq 1 ]; then echo "ERROR: GitGuardian found secrets in the deploy artifact - artifact removed, build blocked" >&2; rm -rf to-deploy; exit 1; fi
if [ "$GG_RC" -ne 0 ]; then echo "ERROR: GitGuardian scan could not complete (ggshield exit $GG_RC - network/auth error, not a finding) - artifact removed, build blocked, re-run" >&2; rm -rf to-deploy; exit 1; fi
echo "GitGuardian: deploy artifact scan clean"
