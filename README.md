# lilac
it works lmao

[blog post](https://www.r58playz.dev/post/lilac-the-device-policy-story)

## build instructions
 - install `protobuf` and `openssl` (plain system OpenSSL, no BoringSSL build needed)
 - build the protobuf files - `make proto` (or `protoc -I proto proto/* --cpp_out=.`)
 - run `make`

## run instructions
 - change the release channel to `testimage-channel` in `/etc/lsb-release`
 - add `--disable-policy-key-verification` to command line flags (update: you only need to restart chrome with this flag once after you replace the policies)
 - run policyeditor on a `policy.*` in `/var/lib/devicesettings`
 - overwrite policies and `owner.key` (`owner.key` is saved as `<filename>.key`)

### or, automated
 - `./scripts/build.sh` builds `lilac` on a normal Linux box (installs
   protobuf/openssl dev packages if missing), and with `--release TAG` also
   publishes the binary to a GitHub release (`gh` CLI, logged in).
 - on the ChromeOS device itself (dev-mode shell, rootfs verification
   already removed), just:
   ```
   sudo bash run.sh
   ```
   With no arguments it uses a hardcoded link to this repo's published
   release (currently tag `v1`), checked against a hardcoded sha256, so
   it doesn't even need to call the GitHub API. It bootstraps whatever
   it needs along the way (tries `dev_install`/`emerge` first for
   `curl`/`python3`/`sha256sum`/`coreutils`; if that's not available or
   doesn't work it falls back to `wget` or `python3`'s own `urllib`/
   `hashlib` instead of just giving up), then sets the release channel +
   chrome flag, patches every `policy.*` in `/var/lib/devicesettings`,
   and prints how to apply it. Add `--restart` to also turn off wifi and
   run `restart ui` automatically instead of printing the command.
   `--dry-run` previews with no writes. Pass `--repo`/`--tag`/`--asset`
   to point at a different release instead (switches to a live GitHub
   API lookup, which needs python3); `--no-install-deps` to skip the
   auto-install and just use whatever's already on the device.
 - whenever a new release is published with `build.sh --release TAG`,
   update `DEFAULT_TAG`/`DEFAULT_SHA256` near the top of `run.sh` to
   match, so the no-argument default keeps pointing at the right binary.
 - the binary `build.sh` produces is dynamically linked against this
   machine's protobuf/openssl/abseil - it won't run on stock ChromeOS
   unless built in a matching environment (or linked with `--static`, if
   you have static libs for those available).

## notes
 - you probably need to keep wifi off / fake network error / overwrite policies and restart ui for this to persist
   - apparently not... i have had lilac edited policies with wifi on for multiple weeks, it may not show as online on gac when syncing policies due to a signature error because i overwrite the policy sig
 - policies sync every time chrome starts meaning `restart ui` will reload policies + try to fetch them
 - protobuf bindings and even the editor may need to be adjusted for different chrome versions i.e. 81 has a completely different policy blob layout which might not allow this editing
