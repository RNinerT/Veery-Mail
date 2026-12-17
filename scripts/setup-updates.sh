#!/usr/bin/env bash
# One-time setup for automatic updates. Creates the update-signing key with Sparkle's
# generate_keys: the private key goes into your login Keychain (never into this repo), and the
# public key is written to Resources/UpdatePublicKey.txt, which is safe to commit.
#
# Run once on the Mac you release from:   ./scripts/setup-updates.sh
# To also release from GitHub Actions:   ./scripts/setup-updates.sh --export-private-key
#   (writes the private key to ~/Desktop/veery-update-private-key.txt for the
#    SPARKLE_PRIVATE_KEY secret; delete that file afterwards)
set -euo pipefail
cd "$(dirname "$0")/.."

swift package resolve >/dev/null
TOOLS="$(dirname "$(find .build/artifacts -type f -path '*Sparkle*/bin/generate_keys' | head -1)")"
[ -x "$TOOLS/generate_keys" ] || { echo "Couldn't find Sparkle's generate_keys tool." >&2; exit 1; }

# Creates the key if the Keychain doesn't have one yet; otherwise reuses it.
"$TOOLS/generate_keys" >/dev/null
PUBLIC="$("$TOOLS/generate_keys" -p | tr -d '[:space:]')"
[ -n "$PUBLIC" ] || { echo "No public key was produced." >&2; exit 1; }
echo "$PUBLIC" > Resources/UpdatePublicKey.txt
echo "Public key saved to Resources/UpdatePublicKey.txt: $PUBLIC"
echo "Keep the private key safe: it's in your login Keychain as 'Private key for signing Sparkle updates'."

if [[ "${1:-}" == "--export-private-key" ]]; then
    OUT="$HOME/Desktop/veery-update-private-key.txt"
    "$TOOLS/generate_keys" -x "$OUT"
    echo "Private key exported to $OUT. Add it as the SPARKLE_PRIVATE_KEY repository secret, then delete the file."
fi
