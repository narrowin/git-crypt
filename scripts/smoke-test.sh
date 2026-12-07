#!/usr/bin/env bash
#
# smoke-test.sh — End-to-end verification for git-crypt.
#
# Upstream has no tests, so we build our own. Pure shell, no framework,
# no dependencies beyond git and the built binary.
#
# Bash 3.2+ compatible (macOS ships 3.2). No associative arrays, no |&,
# no mapfile, no test framework.
#
# Usage:
#   ./scripts/smoke-test.sh                    # test ./git-crypt (default)
#   ./scripts/smoke-test.sh ./build/git-crypt  # test a specific binary
#
# Set GIT_CRYPT_UPSTREAM to an upstream git-crypt binary (for example the
# distribution package, /usr/bin/git-crypt) to also test switching between it
# and this build in the same repository.

set -euo pipefail

# Prevent git context from leaking in from the caller (e.g. build worktree)
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_CEILING_DIRECTORIES 2>/dev/null || true

# Ignore the caller's git config (diff.external, aliases, hooks paths, ...).
# Tests set their own repo-local identity.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1

GIT_CRYPT="${1:-./git-crypt}"

# Resolve to absolute path
case "$GIT_CRYPT" in
    /*) ;;
    *)  GIT_CRYPT="$(cd "$(dirname "$GIT_CRYPT")" && pwd)/$(basename "$GIT_CRYPT")" ;;
esac

if [ ! -x "$GIT_CRYPT" ]; then
    echo "error: git-crypt binary not found or not executable: $GIT_CRYPT" >&2
    exit 1
fi

TMPDIR_BASE="$(mktemp -d "${TMPDIR:-/tmp}/git-crypt-test.XXXXXX")"
PASS_COUNT=0
FAIL_COUNT=0

cleanup() {
    rm -rf "$TMPDIR_BASE"
}

trap cleanup EXIT

# ── Helpers ───────────────────────────────────────────────────────────────────

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "  PASS: $1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    echo "  FAIL: $1" >&2
    if [ -n "${2:-}" ]; then
        echo "        $2" >&2
    fi
    exit 1
}

# Create a fresh git repo with local identity and return its path.
make_repo() {
    local name="${1:-repo}"
    local dir="$TMPDIR_BASE/$name"
    mkdir -p "$dir"
    git -C "$dir" init -q
    git -C "$dir" config user.name "Test User"
    git -C "$dir" config user.email "test@example.com"
    echo "$dir"
}

# Set up a repo with git-crypt initialized, .gitattributes for secret.*, and
# an initial commit. Returns the repo path.
make_encrypted_repo() {
    local name="${1:-encrypted}"
    local dir
    dir="$(make_repo "$name")"

    (cd "$dir" && "$GIT_CRYPT" init)

    printf 'secret.* filter=git-crypt diff=git-crypt\n' > "$dir/.gitattributes"
    git -C "$dir" add .gitattributes
    git -C "$dir" commit -q -m "add gitattributes"

    echo "$dir"
}

# Set up a repo using a migrated legacy key, which has no PR #210 skip_empty
# header flag. This matches existing repos created before that PR.
make_old_key_encrypted_repo() {
    local name="${1:-old-key-encrypted}"
    local dir
    dir="$(make_repo "$name")"

    local legacy_key="$TMPDIR_BASE/$name.legacy.key"
    local migrated_key="$TMPDIR_BASE/$name.migrated.key"
    dd if=/dev/urandom of="$legacy_key" bs=96 count=1 2>/dev/null \
        || fail "old-key setup" "unable to create legacy key fixture"
    "$GIT_CRYPT" migrate-key "$legacy_key" "$migrated_key" >/dev/null 2>&1 \
        || fail "old-key setup" "unable to migrate legacy key fixture"

    printf 'secret.* filter=git-crypt diff=git-crypt\n' > "$dir/.gitattributes"
    git -C "$dir" add .gitattributes
    git -C "$dir" commit -q -m "add gitattributes"

    (cd "$dir" && "$GIT_CRYPT" unlock "$migrated_key") \
        || fail "old-key setup" "unable to unlock with migrated legacy key"

    echo "$dir"
}

# Create a secret file, commit it, and export the key.
setup_secret_and_key() {
    local dir="$1"
    local content="${2:-This is secret content.}"
    local filename="${3:-secret.txt}"

    printf '%s' "$content" > "$dir/$filename"
    git -C "$dir" add "$filename"
    git -C "$dir" commit -q -m "add $filename"

    (cd "$dir" && "$GIT_CRYPT" export-key "$TMPDIR_BASE/test.key")
}

# ── Core tests ────────────────────────────────────────────────────────────────

echo "==> Core tests"

# Test 1: Binary check — version exits 0 and identifies the fork build
test_version() {
    local output
    output="$("$GIT_CRYPT" --version 2>&1)" || fail "version" "exit code $?"
    case "$output" in
        git-crypt*[0-9]*.[0-9]*-narrowin*) ;;
        *) fail "version" "unexpected output: $output" ;;
    esac
    pass "version: $output"
}

# Test 2: Init — creates .git/git-crypt, the same path upstream git-crypt uses
test_init() {
    local dir
    dir="$(make_repo "init-test")"

    (cd "$dir" && "$GIT_CRYPT" init) || fail "init" "exit code $?"

    if [ ! -f "$dir/.git/git-crypt/keys/default" ]; then
        fail "init" "key not created at .git/git-crypt/keys/default"
    fi
    if [ -e "$dir/.git/common" ]; then
        fail "init" ".git/common created (v0.8.0-narrowin layout)"
    fi
    pass "init"
}

# Test 3: Encrypt cycle — committed content is encrypted in object store
test_encrypt() {
    local dir
    dir="$(make_encrypted_repo "encrypt-test")"
    local content="This is secret content."

    printf '%s' "$content" > "$dir/secret.txt"
    git -C "$dir" add secret.txt
    git -C "$dir" commit -q -m "add secret"

    # Check object store — encrypted files start with \x00GITCRYPT
    local blob
    blob="$(git -C "$dir" show HEAD:secret.txt | head -c 10 | xxd -p)"
    case "$blob" in
        00474954435259505400*) ;; # \x00GITCRYPT
        *) fail "encrypt" "blob doesn't start with GITCRYPT header: $blob" ;;
    esac
    pass "encrypt"
}

# Test 4: Export key
test_export_key() {
    local dir
    dir="$(make_encrypted_repo "export-key-test")"

    printf 'secret' > "$dir/secret.txt"
    git -C "$dir" add secret.txt
    git -C "$dir" commit -q -m "add secret"

    local keyfile="$TMPDIR_BASE/export-test.key"
    (cd "$dir" && "$GIT_CRYPT" export-key "$keyfile") || fail "export-key" "exit code $?"

    if [ ! -s "$keyfile" ]; then
        fail "export-key" "key file is empty or missing"
    fi
    pass "export-key"
}

# Test 5: Lock
test_lock() {
    local dir
    dir="$(make_encrypted_repo "lock-test")"
    local content="Lock test secret."

    setup_secret_and_key "$dir" "$content"

    (cd "$dir" && "$GIT_CRYPT" lock) || fail "lock" "exit code $?"

    # Encrypted files are larger than plaintext (header + nonce). Compare sizes.
    local plain_len locked_len
    plain_len="${#content}"
    locked_len="$(wc -c < "$dir/secret.txt" | tr -d '[:space:]')"
    if [ "$locked_len" -le "$plain_len" ]; then
        fail "lock" "file size $locked_len not larger than plaintext $plain_len — not encrypted"
    fi
    pass "lock"
}

# Test 6: Unlock
test_unlock() {
    local dir
    dir="$(make_encrypted_repo "unlock-test")"
    local content="Unlock test secret."

    setup_secret_and_key "$dir" "$content"

    (cd "$dir" && "$GIT_CRYPT" lock)
    (cd "$dir" && "$GIT_CRYPT" unlock "$TMPDIR_BASE/test.key") || fail "unlock" "exit code $?"

    local wc
    wc="$(cat "$dir/secret.txt")"
    if [ "$wc" != "$content" ]; then
        fail "unlock" "content mismatch after unlock: got '$wc'"
    fi
    pass "unlock"
}

# Test 7: Status
test_status() {
    local dir
    dir="$(make_encrypted_repo "status-test")"

    printf 'status secret' > "$dir/secret.txt"
    git -C "$dir" add secret.txt
    git -C "$dir" commit -q -m "add secret"

    local output
    output="$(cd "$dir" && "$GIT_CRYPT" status 2>&1)" || fail "status" "exit code $?"
    case "$output" in
        *secret.txt*) ;;
        *) fail "status" "secret.txt not listed in status output" ;;
    esac
    pass "status"
}

test_version
test_init
test_encrypt
test_export_key
test_lock
test_unlock
test_status

# ── PR-specific tests ─────────────────────────────────────────────────────────

echo "==> PR-specific tests"

# PR #311: Small files — 1-byte file survives encrypt/lock/unlock
test_pr311_small_files() {
    local dir
    dir="$(make_encrypted_repo "pr311-test")"
    local content="X"

    setup_secret_and_key "$dir" "$content" "secret.small"

    (cd "$dir" && "$GIT_CRYPT" lock)

    local locked_len
    locked_len="$(wc -c < "$dir/secret.small" | tr -d '[:space:]')"
    if [ "$locked_len" -le 1 ]; then
        fail "PR#311 small files" "file size $locked_len after lock — not encrypted"
    fi

    (cd "$dir" && "$GIT_CRYPT" unlock "$TMPDIR_BASE/test.key")

    local wc
    wc="$(cat "$dir/secret.small")"
    if [ "$wc" != "$content" ]; then
        fail "PR#311 small files" "content mismatch after unlock: got '$wc', expected '$content'"
    fi
    pass "PR#311 small files (1-byte file survives lock/unlock)"
}

# PR #334: Worktrees — a new worktree checks out decrypted, and lock/unlock
# work inside it
test_pr334_worktrees() {
    local dir
    dir="$(make_encrypted_repo "pr334-test")"
    local content="Worktree secret content."

    setup_secret_and_key "$dir" "$content"

    # git worktree add runs the smudge filter; it must find the shared key
    local wt_dir="$TMPDIR_BASE/pr334-worktree"
    git -C "$dir" worktree add -q "$wt_dir" HEAD \
        || fail "PR#334 worktrees" "git worktree add failed"

    local wc
    wc="$(cat "$wt_dir/secret.txt")"
    if [ "$wc" != "$content" ]; then
        fail "PR#334 worktrees" "new worktree not decrypted: got '$wc'"
    fi

    (cd "$wt_dir" && "$GIT_CRYPT" lock) || fail "PR#334 worktrees" "lock in worktree failed"

    local locked_len
    locked_len="$(wc -c < "$wt_dir/secret.txt" | tr -d '[:space:]')"
    if [ "$locked_len" -le "${#content}" ]; then
        fail "PR#334 worktrees" "file size $locked_len after lock — not encrypted"
    fi

    (cd "$wt_dir" && "$GIT_CRYPT" unlock "$TMPDIR_BASE/test.key") || fail "PR#334 worktrees" "unlock in worktree failed"

    wc="$(cat "$wt_dir/secret.txt")"
    if [ "$wc" != "$content" ]; then
        fail "PR#334 worktrees" "content mismatch in worktree: got '$wc'"
    fi

    # Clean up worktree
    git -C "$dir" worktree remove "$wt_dir" 2>/dev/null || rm -rf "$wt_dir"

    pass "PR#334 worktrees (new worktree decrypted, lock/unlock in worktree)"
}

# PR #180: Merge driver — merging branches with secret file changes
test_pr180_merge_driver() {
    local dir
    dir="$(make_encrypted_repo "pr180-test")"

    # Base: a multi-line secret so merge has something to work with
    printf 'line one\nline two\nline three\n' > "$dir/secret.txt"
    git -C "$dir" add secret.txt
    git -C "$dir" commit -q -m "add secret"
    (cd "$dir" && "$GIT_CRYPT" export-key "$TMPDIR_BASE/test.key")

    # Update .gitattributes to include merge driver
    printf 'secret.* filter=git-crypt diff=git-crypt merge=git-crypt\n' > "$dir/.gitattributes"
    git -C "$dir" add .gitattributes
    git -C "$dir" commit -q -m "add merge driver attribute"

    local base_branch
    base_branch="$(git -C "$dir" rev-parse --abbrev-ref HEAD)"

    # Branch A: modify the END of the file
    git -C "$dir" checkout -q -b branch-a
    printf 'line one\nline two\nline three\nbranch A addition\n' > "$dir/secret.txt"
    git -C "$dir" add secret.txt
    git -C "$dir" commit -q -m "branch A change"

    # Branch B: modify the BEGINNING of the file (non-overlapping)
    git -C "$dir" checkout -q "$base_branch"
    git -C "$dir" checkout -q -b branch-b
    printf 'branch B addition\nline one\nline two\nline three\n' > "$dir/secret.txt"
    git -C "$dir" add secret.txt
    git -C "$dir" commit -q -m "branch B change"

    # Merge branch-a into branch-b — merge driver should decrypt, merge, re-encrypt
    if git -C "$dir" merge --no-edit branch-a 2>/dev/null; then
        # Non-overlapping changes: driver should auto-resolve
        local result
        result="$(cat "$dir/secret.txt")"
        # Verify the merge result contains content from BOTH branches
        case "$result" in
            *"branch A addition"*"branch B addition"*|*"branch B addition"*"branch A addition"*)
                pass "PR#180 merge driver (auto-resolved non-overlapping changes)"
                ;;
            *)
                fail "PR#180 merge driver" "auto-merge didn't contain both changes: $result"
                ;;
        esac
    else
        # If conflict, verify markers are plaintext (not encrypted garbage)
        local markers
        markers="$(cat "$dir/secret.txt")"
        case "$markers" in
            *"<<<<<"*"======"*">>>>>"*)
                # Conflict markers in plaintext — merge driver decrypted correctly
                git -C "$dir" checkout --theirs secret.txt
                git -C "$dir" add secret.txt
                git -C "$dir" commit -q -m "resolve merge" --no-edit
                pass "PR#180 merge driver (plaintext conflict markers — driver working)"
                ;;
            *)
                fail "PR#180 merge driver" "conflict output is not readable plaintext"
                ;;
        esac
    fi
}

# Diff driver — textconv uses 'cat' so diffs show decrypted plaintext
test_diff_driver() {
    local dir
    dir="$(make_encrypted_repo "diff-test")"

    printf 'original secret\n' > "$dir/secret.txt"
    git -C "$dir" add secret.txt
    git -C "$dir" commit -q -m "add secret"

    printf 'modified secret\n' > "$dir/secret.txt"
    git -C "$dir" add secret.txt
    git -C "$dir" commit -q -m "modify secret"

    # Verify textconv is set to 'cat' (our fix)
    local textconv
    textconv="$(git -C "$dir" config diff.git-crypt.textconv 2>/dev/null)"
    if [ "$textconv" != "cat" ]; then
        fail "diff driver" "textconv is '$textconv', expected 'cat'"
    fi

    # Compare two commits — must show decrypted plaintext diff
    local diff_output
    diff_output="$(git -C "$dir" diff HEAD~1 HEAD -- secret.txt 2>&1)"

    case "$diff_output" in
        *"-original secret"*"+modified secret"*)
            pass "diff driver (shows decrypted plaintext in diffs)"
            ;;
        *"Binary"*)
            fail "diff driver" "diff shows raw binary — textconv not working"
            ;;
        *)
            fail "diff driver" "expected decrypted diff, got: $diff_output"
            ;;
    esac
}

# PR #210: Empty files — 0-byte file stays empty after lock/unlock (supersedes #162)
test_pr210_empty_files() {
    local dir
    dir="$(make_encrypted_repo "pr210-test")"

    # Create an empty secret file
    touch "$dir/secret.empty"
    git -C "$dir" add secret.empty
    git -C "$dir" commit -q -m "add empty secret"

    # The committed blob should be empty (not encrypted) — that's the #210 fix
    local blob_size
    blob_size="$(git -C "$dir" cat-file -s HEAD:secret.empty)"
    if [ "$blob_size" != "0" ]; then
        fail "PR#210 empty files" "committed blob is $blob_size bytes (should be 0 — not encrypted)"
    fi

    (cd "$dir" && "$GIT_CRYPT" export-key "$TMPDIR_BASE/test.key")

    local lock_output
    lock_output="$(cd "$dir" && "$GIT_CRYPT" lock 2>&1)" \
        || fail "PR#210 empty files" "lock failed: $lock_output"

    # After lock, empty file should remain empty (not corrupted)
    local size
    size="$(wc -c < "$dir/secret.empty" | tr -d '[:space:]')"
    if [ "$size" != "0" ]; then
        fail "PR#210 empty files" "empty file became $size bytes after lock"
    fi

    local unlock_output
    unlock_output="$(cd "$dir" && "$GIT_CRYPT" unlock "$TMPDIR_BASE/test.key" 2>&1)" \
        || fail "PR#210 empty files" "unlock failed: $unlock_output"
    case "$unlock_output" in
        *"Warning: file not encrypted"*) fail "PR#210 empty files" "unlock warned on expected 0-byte blob: $unlock_output" ;;
    esac

    size="$(wc -c < "$dir/secret.empty" | tr -d '[:space:]')"
    if [ "$size" != "0" ]; then
        fail "PR#210 empty files" "empty file became $size bytes after unlock"
    fi

    # Verify non-empty files next to the empty one still encrypt properly
    printf 'not empty' > "$dir/secret.notempty"
    git -C "$dir" add secret.notempty
    git -C "$dir" commit -q -m "add non-empty secret"

    local notempty_blob
    notempty_blob="$(git -C "$dir" cat-file -p HEAD:secret.notempty | head -c 10 | xxd -p)"
    case "$notempty_blob" in
        00474954435259505400*) ;; # \x00GITCRYPT header — encrypted
        *) fail "PR#210 empty files" "non-empty file wasn't encrypted (regression)" ;;
    esac

    pass "PR#210 empty files (0-byte stays empty, non-empty still encrypts)"
}

# Existing repos have keys without PR #210's skip_empty flag. Empty files must
# still clean to 0 bytes so old repos get the same behavior as new repos.
test_empty_files_old_keys() {
    local dir
    dir="$(make_old_key_encrypted_repo "old-key-empty-test")"

    touch "$dir/secret.empty"
    git -C "$dir" add secret.empty
    git -C "$dir" commit -q -m "add empty secret with old key"

    local blob_size
    blob_size="$(git -C "$dir" cat-file -s HEAD:secret.empty)"
    if [ "$blob_size" != "0" ]; then
        fail "old-key empty files" "committed blob is $blob_size bytes (should be 0)"
    fi

    printf 'not empty' > "$dir/secret.notempty"
    git -C "$dir" add secret.notempty
    git -C "$dir" commit -q -m "add non-empty secret with old key"

    local notempty_blob
    notempty_blob="$(git -C "$dir" cat-file -p HEAD:secret.notempty | head -c 10 | xxd -p)"
    case "$notempty_blob" in
        00474954435259505400*) ;;
        *) fail "old-key empty files" "non-empty file wasn't encrypted (regression)" ;;
    esac

    pass "old-key empty files (0-byte stays empty, non-empty still encrypts)"
}

# The original empty-file failure surfaced through git's stash machinery, which
# merge --autostash also uses. Exercise that path with an old key.
test_empty_files_old_keys_stash_merge() {
    local dir
    dir="$(make_old_key_encrypted_repo "old-key-stash-merge-test")"

    printf 'base public\n' > "$dir/public.txt"
    printf 'base local\n' > "$dir/local.txt"
    touch "$dir/secret.empty"
    git -C "$dir" add public.txt local.txt secret.empty
    git -C "$dir" commit -q -m "add base files"

    local base_branch
    base_branch="$(git -C "$dir" rev-parse --abbrev-ref HEAD)"

    git -C "$dir" checkout -q -b feature
    git -C "$dir" checkout -q "$base_branch"
    printf 'main branch change\n' >> "$dir/public.txt"
    git -C "$dir" add public.txt
    git -C "$dir" commit -q -m "main branch change"

    git -C "$dir" checkout -q feature
    printf 'dirty local change\n' >> "$dir/local.txt"

    local stash_output
    stash_output="$(git -C "$dir" stash create 2>&1)" \
        || fail "old-key stash" "git stash create failed: $stash_output"
    case "$stash_output" in
        *"fatal: stash failed"*) fail "old-key stash" "$stash_output" ;;
    esac

    local merge_output
    merge_output="$(git -C "$dir" merge --autostash "$base_branch" 2>&1)" \
        || fail "old-key merge autostash" "$merge_output"

    case "$(cat "$dir/public.txt")" in
        *"main branch change"*) ;;
        *) fail "old-key merge autostash" "merge did not bring in main branch change" ;;
    esac
    case "$(cat "$dir/local.txt")" in
        *"dirty local change"*) ;;
        *) fail "old-key merge autostash" "autostash did not restore local change" ;;
    esac

    pass "old-key empty files (stash/create and merge --autostash succeed)"
}

# ── Upgrade and migration tests ──────────────────────────────────────────────

# v0.8.0-narrowin kept keys in .git/common/git-crypt. The first git-crypt run
# must move them to .git/git-crypt, where upstream git-crypt looks too.
test_migrate_narrowin_state_dir() {
    local dir
    dir="$(make_encrypted_repo "migrate-narrowin-test")"
    local content="Migrated secret."

    setup_secret_and_key "$dir" "$content"

    mkdir -p "$dir/.git/common"
    mv "$dir/.git/git-crypt" "$dir/.git/common/git-crypt"

    printf ' changed' >> "$dir/secret.txt"
    git -C "$dir" commit -q -a -m "change after upgrade" \
        || fail "migrate v0.8.0-narrowin keys" "commit failed with keys in .git/common/git-crypt"

    if [ ! -f "$dir/.git/git-crypt/keys/default" ]; then
        fail "migrate v0.8.0-narrowin keys" "key not moved to .git/git-crypt/keys/default"
    fi
    if [ -e "$dir/.git/common" ]; then
        fail "migrate v0.8.0-narrowin keys" ".git/common left behind"
    fi

    (cd "$dir" && "$GIT_CRYPT" lock) || fail "migrate v0.8.0-narrowin keys" "lock failed"
    if [ -e "$dir/.git/git-crypt/keys/default" ]; then
        fail "migrate v0.8.0-narrowin keys" "lock left the key on disk"
    fi
    (cd "$dir" && "$GIT_CRYPT" unlock "$TMPDIR_BASE/test.key") || fail "migrate v0.8.0-narrowin keys" "unlock failed"

    local wc
    wc="$(cat "$dir/secret.txt")"
    if [ "$wc" != "$content changed" ]; then
        fail "migrate v0.8.0-narrowin keys" "content mismatch after lock/unlock: got '$wc'"
    fi
    pass "migrate v0.8.0-narrowin keys (.git/common/git-crypt -> .git/git-crypt)"
}

# Keys in both locations: move missing keys, drop identical duplicates, keep
# differing keys untouched.
test_migrate_both_state_dirs() {
    local dir
    dir="$(make_encrypted_repo "migrate-both-test")"

    setup_secret_and_key "$dir" "Both locations secret."

    local legacy_keys="$dir/.git/common/git-crypt/keys"
    local keys="$dir/.git/git-crypt/keys"
    mkdir -p "$legacy_keys"
    cp "$keys/default" "$legacy_keys/default"
    dd if=/dev/urandom of="$TMPDIR_BASE/other.key" bs=64 count=1 2>/dev/null
    cp "$TMPDIR_BASE/other.key" "$legacy_keys/other"

    printf ' changed' >> "$dir/secret.txt"
    git -C "$dir" commit -q -a -m "change with keys in both locations" \
        || fail "migrate both locations" "commit failed"

    if ! cmp -s "$TMPDIR_BASE/other.key" "$keys/other"; then
        fail "migrate both locations" "missing key not moved intact"
    fi
    if [ -e "$dir/.git/common" ]; then
        fail "migrate both locations" ".git/common left behind after identical duplicate"
    fi

    # A differing key with the same name must not be deleted or used
    cp "$keys/default" "$TMPDIR_BASE/default.before"
    mkdir -p "$legacy_keys"
    dd if=/dev/urandom of="$legacy_keys/default" bs=64 count=1 2>/dev/null

    printf ' again' >> "$dir/secret.txt"
    git -C "$dir" commit -q -a -m "change with differing legacy key" \
        || fail "migrate both locations" "commit failed with differing legacy key"

    if [ ! -f "$legacy_keys/default" ]; then
        fail "migrate both locations" "differing legacy key was deleted"
    fi
    if ! cmp -s "$TMPDIR_BASE/default.before" "$keys/default"; then
        fail "migrate both locations" "standard key was overwritten"
    fi
    pass "migrate both locations (missing moved, duplicate dropped, differing kept)"
}

# Switch between an upstream git-crypt and this build in one repository, the
# way a user does after installing this fork ahead of the distribution package
# in PATH. Filters are configured with the bare name "git-crypt", so whichever
# binary comes first in PATH runs them.
test_switch_from_upstream() {
    if [ -z "${GIT_CRYPT_UPSTREAM:-}" ]; then
        echo "  SKIP: switch from upstream (set GIT_CRYPT_UPSTREAM to an upstream binary)"
        return 0
    fi

    local up_bin="$TMPDIR_BASE/upstream-bin"
    local fork_bin="$TMPDIR_BASE/fork-bin"
    mkdir -p "$up_bin" "$fork_bin"
    ln -s "$GIT_CRYPT_UPSTREAM" "$up_bin/git-crypt"
    ln -s "$GIT_CRYPT" "$fork_bin/git-crypt"

    local dir
    dir="$(make_repo "switch-upstream-test")"
    local content="Upstream secret."
    local key="$TMPDIR_BASE/upstream.key"

    (cd "$dir" && PATH="$up_bin:$PATH" git-crypt init >/dev/null) \
        || fail "switch from upstream" "upstream init failed"
    printf 'secret.* filter=git-crypt diff=git-crypt\n' > "$dir/.gitattributes"
    printf '%s' "$content" > "$dir/secret.txt"
    PATH="$up_bin:$PATH" git -C "$dir" add .gitattributes secret.txt
    PATH="$up_bin:$PATH" git -C "$dir" commit -q -m "set up with upstream"
    (cd "$dir" && PATH="$up_bin:$PATH" git-crypt export-key "$key")

    # Now this build comes first in PATH
    printf ' changed' >> "$dir/secret.txt"
    PATH="$fork_bin:$PATH" git -C "$dir" commit -q -a -m "change with fork" \
        || fail "switch from upstream" "commit with fork failed on upstream-unlocked repo"

    local wt_dir="$TMPDIR_BASE/switch-upstream-worktree"
    PATH="$fork_bin:$PATH" git -C "$dir" worktree add -q "$wt_dir" HEAD \
        || fail "switch from upstream" "git worktree add failed"
    if [ "$(cat "$wt_dir/secret.txt")" != "$content changed" ]; then
        fail "switch from upstream" "new worktree not decrypted"
    fi
    git -C "$dir" worktree remove --force "$wt_dir"

    (cd "$dir" && PATH="$fork_bin:$PATH" git-crypt lock) \
        || fail "switch from upstream" "fork lock failed on upstream-unlocked repo"
    (cd "$dir" && PATH="$fork_bin:$PATH" git-crypt unlock "$key") \
        || fail "switch from upstream" "fork unlock failed"

    # And back: upstream must still find the key the fork wrote
    (cd "$dir" && PATH="$up_bin:$PATH" git-crypt lock) \
        || fail "switch from upstream" "upstream lock failed after fork unlock"
    case "$(head -c 10 "$dir/secret.txt" | xxd -p)" in
        00474954435259505400*) ;;
        *) fail "switch from upstream" "secret.txt not encrypted after upstream lock" ;;
    esac

    pass "switch from upstream ($("$GIT_CRYPT_UPSTREAM" --version 2>&1) <-> this build)"
}

test_pr311_small_files
test_pr334_worktrees
test_pr180_merge_driver
test_diff_driver
test_pr210_empty_files
test_empty_files_old_keys
test_empty_files_old_keys_stash_merge

echo "==> Upgrade and migration tests"

test_migrate_narrowin_state_dir
test_migrate_both_state_dirs
test_switch_from_upstream

# ── Summary ───────────────────────────────────────────────────────────────────

echo ""
echo "==> All tests passed ($PASS_COUNT/$PASS_COUNT)"
