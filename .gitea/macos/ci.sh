#!/bin/bash
# ClaudeBar's macOS build and test, run inside a throwaway Tart VM (macOS 26 + Xcode 26.5)
# on the build Mac by common/macos-ci (bin/tart-ci), from .gitea/workflows/macos.yml.
# cwd = the source.
#
# The tests need Xcode: XCTest isn't in the Command Line Tools, so `swift test` can't run
# on a Mac without Xcode. This is where they run.
set -euo pipefail
xcodebuild -version
swift --version

echo '== swift build --build-tests'
swift build --build-tests

echo '== swift test'
swift test --skip-build

# The release bundle, ad-hoc signed and verified by build.sh, the same way it's built by hand.
echo '== release app bundle (build.sh)'
bash ./build.sh
APP=.build/release/ClaudeBar.app

# The repo's own certificate (secret SIGNING_CERT_P12), via the shared runner's
# bin/sign-app, keeps the app's identity (Keychain access, notification permission) the
# same from build to build. Without the secret the bundle stays ad-hoc signed, and
# install-build re-signs it with the installing Mac's own identity.
bash "$CI_SIGN_APP" "$APP"

# ditto keeps the bundle's symlinks, permissions and resource forks; a plain zip doesn't.
ditto -c -k --sequesterRsrc --keepParent "$APP" "$CI_ARTIFACTS/ClaudeBar.zip"
echo "== ClaudeBar.zip: $(du -h "$CI_ARTIFACTS/ClaudeBar.zip" | cut -f1)"

# Launch smoke test (advisory): catches a crash at launch, such as a missing resource
# bundle. There are no Claude credentials in the VM, so the app only gets as far as
# "Not logged in".
echo '== launch smoke test'
open "$APP" || true
sleep 10
if pgrep -x ClaudeBar >/dev/null; then
  echo 'ClaudeBar still running after 10 s'
  pkill -x ClaudeBar || true
else
  echo '::warning::ClaudeBar was not running 10 s after launch (crashed, or no GUI session in the VM)'
fi
