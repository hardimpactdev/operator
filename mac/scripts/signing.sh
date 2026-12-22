# The one identity that signs Operator, for development builds, installs and releases,
# on every Mac that builds them. Sourced by the build scripts.
#
# macOS keeps an app's permissions (microphone, Accessibility) for "this bundle ID, signed by a
# Developer ID of this team". Another identity is another app to macOS, and the permissions
# are gone. So there is no per-machine setting: each build Mac imports this certificate and its
# private key (a .p12 exported from Keychain Access) into the login keychain.
# Set OPERATOR_SIGNING_IDENTITY to your own, e.g. "Developer ID Application: Your Name (TEAMID)".
OPERATOR_SIGNING_IDENTITY=${OPERATOR_SIGNING_IDENTITY:-}

require_signing_identity() {
  [[ -n $OPERATOR_SIGNING_IDENTITY ]] || { echo "Set OPERATOR_SIGNING_IDENTITY to your Developer ID Application identity." >&2; exit 1; }
  security find-identity -v -p codesigning | grep -qF "\"$OPERATOR_SIGNING_IDENTITY\"" && return
  printf '%s\n' "The signing identity \"$OPERATOR_SIGNING_IDENTITY\" is not in this Mac's keychain." \
    "Export it with its private key as a .p12 from a Mac that has it (Keychain Access > My Certificates)" \
    "and import it here. Do not sign with another identity: macOS would reset Operator's permissions." >&2
  exit 1
}
