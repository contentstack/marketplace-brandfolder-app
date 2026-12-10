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

# gitguardian-artifact-scan (IS-7341)
# Scan the deploy artifact(s) for secrets before they leave the build. Blocking: a finding fails the build.
# Requires GITGUARDIAN_API_KEY in the build environment (CodeBuild project / pipeline env).
# ggshield skips any single file over 10 MB (large app bundles!), so the zip is unpacked and oversized
# files are split into 9 MB parts first - nothing in the artifact goes unscanned.
command -v ggshield >/dev/null 2>&1 || pip install --quiet ggshield
# NOTE: tested via ${VAR:+x} on purpose - build.sh may run under `set -x`, and "$VAR" would echo the key into the build log.
if [ -z "${GITGUARDIAN_API_KEY:+x}" ]; then echo "ERROR: GITGUARDIAN_API_KEY is not set - refusing to build without the secret scan" >&2; exit 1; fi
GG_TMP=$(mktemp -d)
for a in to-deploy/*.zip; do unzip -q -o "$a" -d "$GG_TMP"; done
find "$GG_TMP" -type f -size +9M | while read -r f; do split -b 9m "$f" "$f.ggpart_" && rm -f "$f"; done
GG_RC=0; ggshield secret scan path --recursive --yes "$GG_TMP" || GG_RC=$?
rm -rf "$GG_TMP"
if [ "$GG_RC" -eq 1 ]; then echo "ERROR: GitGuardian found secrets in the deploy artifact - build blocked" >&2; exit 1; fi
if [ "$GG_RC" -ne 0 ]; then echo "ERROR: GitGuardian scan could not complete (ggshield exit $GG_RC - network/auth error, not a finding) - build blocked, re-run" >&2; exit 1; fi
