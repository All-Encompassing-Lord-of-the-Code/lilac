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
 - `sudo bash scripts/run.sh --repo OWNER/NAME [--tag TAG] [--restart]` runs
   on the ChromeOS device itself (dev-mode shell, rootfs verification
   already removed): downloads the release binary, sets the release
   channel + chrome flag, patches every `policy.*` in
   `/var/lib/devicesettings`, and (with `--restart`) turns off wifi and
   restarts the UI. `--dry-run` previews with no writes.
 - the binary `build.sh` produces is dynamically linked against this
   machine's protobuf/openssl/abseil - it won't run on stock ChromeOS
   unless built in a matching environment (or linked with `--static`, if
   you have static libs for those available).

## notes
 - you probably need to keep wifi off / fake network error / overwrite policies and restart ui for this to persist
   - apparently not... i have had lilac edited policies with wifi on for multiple weeks, it may not show as online on gac when syncing policies due to a signature error because i overwrite the policy sig
 - policies sync every time chrome starts meaning `restart ui` will reload policies + try to fetch them
 - protobuf bindings and even the editor may need to be adjusted for different chrome versions i.e. 81 has a completely different policy blob layout which might not allow this editing
