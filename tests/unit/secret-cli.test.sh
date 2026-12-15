#!/usr/bin/env bash
# Unit tests for scripts/lib/secret.sh — the `mesh secret` CLI (non-interactive
# verbs: list / deploy / doctor / dispatch). Interactive verbs (add/set/rm) and
# git-crypt-positive paths need a TTY + git-crypt and are covered by runtime test.
# Bash 3.2 compatible. Isolates $HOME + PATH so composer-home falls back
# deterministically and we never touch the real ~/.composer.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WS="$(cd "$HERE/../.." && pwd)"
SECRET="$WS/scripts/lib/secret.sh"

pass=0; fail=0; fails=""
ok() { pass=$((pass + 1)); }
no() { fail=$((fail + 1)); fails="$fails
  FAIL: $1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAKE_HOME="$TMP/home"; mkdir -p "$FAKE_HOME"
ID="$TMP/identity"; mkdir -p "$ID/secrets/composer"
cat > "$ID/secrets/manifest.yaml" <<'EOF'
version: 1
integrations:
  composer-auth:
    tier: 2
    type: file
    source: secrets/composer/auth.json
    dest_resolver: composer-home
    dest_file: auth.json
    perms: "0600"
  gh:
    tier: 1
    type: login
    check: false
    login: echo would-run-login
  anthropic:
    tier: 2
    type: env-token
    key: ANTHROPIC_API_KEY
EOF
printf '{"http-basic":{}}\n' > "$ID/secrets/composer/auth.json"
printf '# env-token store\nexport ANTHROPIC_API_KEY=sk-test-xyz\n' > "$ID/secrets/secrets.env"

# Fake composer (first on PATH) returns a controlled home with NO side effects,
# so the composer-home resolver is deterministic regardless of the host's real
# composer (git + composer often share a brew bin, so PATH alone can't exclude it).
GITDIR="$(dirname "$(command -v git)")"
mkdir -p "$TMP/bin" "$FAKE_HOME/.composer"
cat > "$TMP/bin/composer" <<EOF
#!/usr/bin/env bash
[ "\$1" = "config" ] && { echo "$FAKE_HOME/.composer"; exit 0; }
exit 0
EOF
chmod +x "$TMP/bin/composer"

REMOTE="$TMP/identity-remote.git"
git init -q "$ID"
git -C "$ID" config user.email t@t
git -C "$ID" config user.name t
git -C "$ID" add secrets/manifest.yaml secrets/composer/auth.json secrets/secrets.env
git -C "$ID" commit -q -m seed
git init -q --bare "$REMOTE"
git -C "$ID" remote add origin "$REMOTE"
git -C "$ID" push -q -u origin HEAD

run() { HOME="$FAKE_HOME" MESH_IDENTITY_DIR="$ID" PATH="$TMP/bin:/usr/bin:/bin:$GITDIR" bash "$SECRET" "$@"; }

# --- list ---
out="$(run list 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok || no "list returns rc0 when table renders and there are no unpushed commits"
printf '%s' "$out" | grep -q "composer-auth" && ok || no "list shows composer-auth"
printf '%s' "$out" | grep -q "gh" && ok || no "list shows gh"
printf '%s' "$out" | grep -q "ready" && ok || no "list shows file status 'ready'"
printf 'pending\n' > "$ID/local-ahead-marker"
git -C "$ID" add local-ahead-marker
git -C "$ID" commit -q -m local-ahead
out="$(run list 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok || no "list returns rc0 when it warns about unpushed commits"
printf '%s' "$out" | grep -q "NOT pushed" && ok || no "list warns when local commits are not pushed"

# --- deploy: composer auth.json lands in the resolved composer home ---
run deploy >/dev/null 2>&1
DEST="$FAKE_HOME/.composer/auth.json"
[ -f "$DEST" ] && ok || no "deploy created $DEST"
[ "$(cat "$DEST" 2>/dev/null)" = '{"http-basic":{}}' ] && ok || no "deployed content matches"
# env-token store deployed to the engine's runtime path
EDST="$FAKE_HOME/.local/state/mesh/secrets.env"
[ -f "$EDST" ] && ok || no "deploy wrote env-token store to $EDST"
grep -q "ANTHROPIC_API_KEY" "$EDST" 2>/dev/null && ok || no "deployed env store contains the token"

# idempotent re-deploy: identical content → no .bak created
run deploy >/dev/null 2>&1
[ -z "$(ls "$FAKE_HOME/.composer/"*.bak-* 2>/dev/null)" ] && ok || no "idempotent deploy made no backup"

# --- deploy: changed canonical → backup + overwrite (user's chosen semantics) ---
printf '{"http-basic":{"x":1}}\n' > "$ID/secrets/composer/auth.json"
run deploy >/dev/null 2>&1
[ -n "$(ls "$FAKE_HOME/.composer/"*.bak-* 2>/dev/null)" ] && ok || no "changed canonical made a backup"
grep -q '"x":1' "$DEST" && ok || no "changed content deployed"

# --- env: show the store path, list keys, load into the current shell ---
out="$(run env --path 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok || no "env --path returns rc0"
[ "$out" = "$EDST" ] && ok || no "env --path prints the runtime store path"

out="$(run env --keys 2>&1)"
printf '%s' "$out" | grep -qx "ANTHROPIC_API_KEY" && ok || no "env --keys lists the key name"

out="$(run env 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok || no "env info returns rc0"
printf '%s' "$out" | grep -q "runtime: $EDST" && ok || no "env info shows the runtime path"
printf '%s' "$out" | grep -q "loaded in this shell" && ok || no "env info reports what is loaded"

# the --print output really loads the value in the calling shell
eval "$(run env --print 2>/dev/null)"
[ "${ANTHROPIC_API_KEY:-}" = "sk-test-xyz" ] && ok || no "env --print exports the token for the current shell"
unset ANTHROPIC_API_KEY

# --install into a *.d fragment dir (the shell in use is zsh; $SHELL decides)
mkdir -p "$FAKE_HOME/.zshrc.d"
out="$(SHELL=/bin/zsh run env --install 2>&1)"; rc=$?
FRAG="$FAKE_HOME/.zshrc.d/98-mesh-secrets.sh"
[ "$rc" -eq 0 ] && ok || no "env --install returns rc0"
[ -f "$FRAG" ] && ok || no "env --install wrote the zsh fragment"
grep -q "mesh/secrets.env" "$FRAG" 2>/dev/null && ok || no "fragment sources the runtime store"
SHELL=/bin/zsh run env --install >/dev/null 2>&1
[ "$(grep -c "mesh-managed\|secrets.env" "$FRAG" 2>/dev/null)" -ge 1 ] && ok || no "second install keeps the fragment"
SHELL=/bin/zsh run env --uninstall >/dev/null 2>&1
[ ! -f "$FRAG" ] && ok || no "env --uninstall removed the fragment"

# --install with no *.d dir → managed block in ~/.zshrc, idempotent, removable
rmdir "$FAKE_HOME/.zshrc.d"
out="$(SHELL=/bin/zsh run env --install 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok || no "env --install (block) returns rc0"
grep -q "BEGIN mesh-managed: mesh-secrets" "$FAKE_HOME/.zshrc" 2>/dev/null && ok || no "block marker written to .zshrc"
SHELL=/bin/zsh run env --install >/dev/null 2>&1
[ "$(grep -c "BEGIN mesh-managed: mesh-secrets" "$FAKE_HOME/.zshrc" 2>/dev/null)" -eq 1 ] && ok || no "block install is idempotent"
SHELL=/bin/zsh run env --uninstall >/dev/null 2>&1
grep -q "mesh-managed: mesh-secrets" "$FAKE_HOME/.zshrc" 2>/dev/null && no "env --uninstall left the block behind" || ok

# no runtime copy + locked source → clear unlock hint, rc!=0
mv "$EDST" "$EDST.saved"
printf '\000GITCRYPT\000ciphertextblob' > "$ID/secrets/secrets.env"
out="$(run env --print 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok || no "env fails when the store is locked"
printf '%s' "$out" | grep -qi "unlock" && ok || no "env locked hint says unlock"
printf '# env-token store\nexport ANTHROPIC_API_KEY=sk-test-xyz\n' > "$ID/secrets/secrets.env"
mv "$EDST.saved" "$EDST"

# --- deploy: ciphertext source (repo locked) → warns + rc!=0, never silent-green ---
# A machine that HAS replicated secrets but is locked must not report success
# with 0 of N deployed — install.sh's `|| log_warn` relies on the non-zero rc.
# NON_INTERACTIVE=1 suppresses the key prompt so the test is deterministic.
printf '\000GITCRYPT\000ciphertextblob' > "$ID/secrets/composer/auth.json"
out="$(HOME="$FAKE_HOME" MESH_IDENTITY_DIR="$ID" NON_INTERACTIVE=1 PATH="$TMP/bin:/usr/bin:/bin:$GITDIR" bash "$SECRET" deploy 2>&1)"; rc=$?
printf '%s' "$out" | grep -qi "unlock" && ok || no "locked source warns to unlock"
[ "$rc" -ne 0 ] && ok || no "locked deploy returns rc!=0 (does not report success)"
printf '%s' "$out" | grep -qi "NOT deployed" && ok || no "locked deploy prints a loud banner"

# --- doctor: reports unhealthy (git-crypt absent in this fixture) with rc!=0 ---
run doctor >/dev/null 2>&1
[ $? -ne 0 ] && ok || no "doctor rc!=0 when git-crypt not set up"

# --- dispatch: unknown verb → rc1 + usage ---
run definitely-not-a-verb >/dev/null 2>&1
[ $? -ne 0 ] && ok || no "unknown verb rc!=0"

# --- dispatch: help ---
run --help 2>&1 | grep -q "Usage: mesh secret" && ok || no "help prints usage"
run env --help 2>&1 | grep -q "Usage: mesh secret env" && ok || no "env --help prints env usage"

# --- empty manifest → friendly list ---
EMPTY="$TMP/empty"; mkdir -p "$EMPTY/secrets"; printf 'version: 1\nintegrations:\n' > "$EMPTY/secrets/manifest.yaml"
HOME="$FAKE_HOME" MESH_IDENTITY_DIR="$EMPTY" PATH="/usr/bin:/bin:$GITDIR" bash "$SECRET" list 2>&1 | grep -qi "no integrations" && ok || no "empty manifest friendly message"

# --- base64 key export + unlock round-trip (real git-crypt only) ---
# The headline UX: password managers are text-only, so the key travels as base64.
if command -v git-crypt >/dev/null 2>&1; then
    . "$WS/scripts/lib/secrets-crypt.sh"
    A="$TMP/repoA"; mkdir -p "$A"
    ( cd "$A" && git init -q && git config user.email t@t && git config user.name t )
    secrets_crypt_attr_ensure "$A" >/dev/null
    ( cd "$A" && git-crypt init ) >/dev/null 2>&1
    mkdir -p "$A/secrets"; printf 'SECRET=topsecret\n' > "$A/secrets/k.env"
    ( cd "$A" && git add -f . && git commit -q -m seed )
    # export the key as base64 (stdout only; warnings go to stderr)
    B64="$(MESH_IDENTITY_DIR="$A" bash "$SECRET" export-key 2>/dev/null | tail -1)"
    [ -n "$B64" ] && ok || no "export-key produced a base64 string"
    # a fresh clone is LOCKED (secret is ciphertext)
    B="$TMP/repoB"; git clone -q "$A" "$B" 2>/dev/null
    [ "$(head -c 9 "$B/secrets/k.env" 2>/dev/null | tr -d '\000')" = "GITCRYPT" ] && ok || no "fresh clone is locked (ciphertext)"
    # unlock the clone with ONLY the base64 string → working tree becomes cleartext
    MESH_IDENTITY_DIR="$B" bash "$SECRET" unlock "$B64" >/dev/null 2>&1
    grep -q "SECRET=topsecret" "$B/secrets/k.env" 2>/dev/null && ok || no "unlock from base64 decrypted the clone"
fi

# --- summary ---
total=$((pass + fail))
if [ "$fail" -eq 0 ]; then
    printf 'secret-cli.test.sh: %d/%d PASS\n' "$pass" "$total"
    exit 0
else
    printf 'secret-cli.test.sh: %d/%d PASS, %d FAIL%b\n' "$pass" "$total" "$fail" "$fails"
    exit 1
fi
