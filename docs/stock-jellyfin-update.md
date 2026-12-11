# Stock Jellyfin Tizen app: Pause-key fix build and in-place update

This runbook builds the **stock** Jellyfin app for Samsung TVs (not
JellyQuest), signs it with the same author certificate as the copy already on
the TVs, and updates the TV copy in place, so the app keeps its server and
login settings.

The `.wgt` is a build output. It is gitignored under `artifacts/` and must not
be committed. Neither must any `.p12` file or certificate password.

## Why

On Samsung TVs running a Web 12 build of the stock Jellyfin app, the app
ignores the remote's **Pause** key (`KEY_PAUSE`, keyCode 19), while Play
and Play/Pause work. This is jellyfin-web issue
[#8484](https://github.com/jellyfin/jellyfin-web/issues/8484): Web 12
dropped `19: 'Pause'` from `KeyNames` in `src/scripts/keyboardNavigation.js`.
PR [#8859](https://github.com/jellyfin/jellyfin-web/pull/8859) restores it.
It was merged into `release-12.z` on 2026-12-03 as
`2c11038f061ec35524fd1df6c756e3c837b83eda`, and it is **not** in tag `v12.4`.
A Jellyfin 12.x server needs a 12.x web build in the app, so the app needs a
build that includes that commit.

> **Check which build the TV runs before updating.**
> Stock builds made with jellyfin-web **10.11.x** still have the
> `19: 'Pause'` mapping (the regression is Web 12 only). If the TV runs such a
> build, the bug has a different cause and this update may not fix it. To see the web version the TV reports, open the server's
> Dashboard → Devices (or Activity) and look at the version of the
> "Jellyfin for Samsung Smart TV" client.

## Pinned inputs

All inputs are in [`scripts/stock-jellyfin.pins`](../scripts/stock-jellyfin.pins):

| Input | Pin |
| --- | --- |
| jellyfin-tizen | `31408c121e34e73c9f50c4e201c05e95140675df` (master, 2025-10-24) |
| jellyfin-web | `2c11038f061ec35524fd1df6c756e3c837b83eda` (release-12.z, PR #8859 merge, package version 12.4.0) |
| Node image | `node:24-bookworm@sha256:2eff7bfe375e165896a9398f15ec98647a1882909c9fb31fca16dd3e1dfe3624` |
| Tizen image | `ghcr.io/georift/install-jellyfin-tizen@sha256:d872a8b7fdb8f9c52e8181a76d3f320fda585c0e059d65d800d2aadad27f0a66` (Tizen CLI 2.5.25) |
| Signing profile | `dev` inside the Tizen image |
| Author leaf SHA-256 | `57:A4:8D:46:86:B3:1A:8C:87:CE:94:A8:7A:F6:D8:DA:01:3F:C1:6B:20:B2:AA:26:53:0F:23:E0:1E:6E:72:CD` |

The app identity comes unchanged from upstream `config.xml`:
`AprZAARz4r.Jellyfin`, package `AprZAARz4r`, version `0.1.0`. The verifier
always requires `config.xml` to have the pinned SHA-256
(`EXPECTED_CONFIG_SHA256`), which is the upstream file byte for byte. With
`REFERENCE_WGT` set to the stock `.wgt` currently installed on the TV, it
also compares `config.xml` and the file lists directly.

Compared with a previous stock build packaged from the full source tree, the
only expected packaged-file difference outside `www/` is that the new build
leaves out `gulpfile.babel.js`. That follows upstream's
`tizen build-web` excludes. The file is a build script that the app never
loads, so its absence does not affect an in-place update.

To move jellyfin-web to a later `release-12.z` commit, update
`JELLYFIN_WEB_COMMIT`. The build stops if the source lacks `19: 'Pause'` or
the built bundle lacks `19:"Pause"`.

## Signing

The TVs run apps signed with the fixed sample author certificate
(`CN=developer`, issued by Samsung Author CA Class, expired 2021-07-22). That
certificate ships in the vitalets/tizen-webos-sdk image, and
`ghcr.io/georift/install-jellyfin-tizen` inherits it as
`/home/developer/author.p12`, with an active profile named `dev` that already
holds the passwords. The build signs with that profile inside the pinned
image, so the script never handles, prints or stores a password, and no
`.p12` leaves the image.

The distributor signature (`signature1.xml`) uses the SDK's Tizen Public
Distributor test certificate, the one the SDK uses for every developer build.

Tizen accepts an update only if it is signed by the same author certificate as
the installed package. Whether a TV accepts an update signed with this
**expired** author certificate is untested. Expect an install-time error, not
a broken app, if it does not.

## Build

Requirements: Docker, git, openssl, unzip, python3. Nothing else is installed
on the host. Node and Tizen tooling run in `--rm` containers.

```sh
scripts/build-stock-jellyfin.sh            # -> artifacts/Jellyfin-PauseFix.wgt
```

The script builds in a fresh `mktemp -d` subdirectory of `WORK_DIR` (default
`$TMPDIR` or `/tmp`) and removes only that subdirectory on exit; set
`KEEP_WORK=1` to keep it. Pass `REFERENCE_WGT=…` to have the final
verification compare against the installed build. It runs these steps:

1. Fetches both repos at their pinned commits and checks the source has the fix.
2. Builds jellyfin-web with `npm ci && npm run build:production`
   (`USE_SYSTEM_FONTS=1`) in the Node image.
3. Builds jellyfin-tizen with `JELLYFIN_WEB_DIR=../jellyfin-web/dist npm ci`.
4. Greps the built `www/*.js` for the `KeyNames` literal
   `13:"Enter",19:"Pause",27:"Escape",…37:"ArrowLeft"` and prints the snippet.
   It anchors on the arrow keys because the `KeyboardEvent.key` polyfill
   tables also map 19 to `"Pause"` whether or not the fix is present.
5. Runs upstream's `tizen build-web -e ".*" -e gulpfile.babel.js -e README.md
   -e "node_modules/*" -e "package*.json" -e "yarn.lock"`, then
   `tizen package -t wgt -s dev`.
6. Runs `scripts/verify-stock-jellyfin.sh` on the result and prints its SHA-256.

The inputs are pinned, but the `.wgt` is not byte-for-byte reproducible:
zip timestamps and npm's transitive install differ between runs. Record the
SHA-256 of the file you actually install.

## Verify

```sh
scripts/verify-stock-jellyfin.sh artifacts/Jellyfin-PauseFix.wgt
# optional, compare with the stock .wgt currently installed on the TV:
REFERENCE_WGT=/path/to/installed-stock.wgt \
    scripts/verify-stock-jellyfin.sh artifacts/Jellyfin-PauseFix.wgt
```

`REFERENCE_WGT` has no default. If it is set but the file is missing or
unreadable, the verifier fails instead of skipping the comparison.

The verifier runs offline, apart from pulling images and the `xmlsec1` apt
package. It checks:

- the `config.xml` identity and its pinned SHA-256, and, with
  `REFERENCE_WGT`, that `config.xml` matches the reference and the
  file-list differences outside `www/`;
- the `19:"Pause"` `KeyNames` entry in the bundle (printed), anchored as in
  the build step;
- the author leaf SHA-256 against the pin;
- that both certificate chains reach the pinned self-signed roots in the
  Tizen image: `Tizen Developers Root Class` for the author (via the
  embedded `Samsung Author CA Class`) and `Tizen Public Distributor Root CA`
  for the distributor. Embedded intermediates are untrusted, the roots are
  pinned by fingerprint, and the check runs at the leaf's issue time because
  the certificates have since expired;
- that both signatures cover every packaged file;
- that `xmlsec1 --verify` accepts `author-signature.xml` and `signature1.xml`.

## In-place update (no uninstall)

> **Do not use `scripts/install-wgt.sh` or `npm run install:tv`.** They are
> for JellyQuest (`JellyQuest.JellyQuest`), and `install-wgt.sh`
> **uninstalls the existing app first** (`vd_appuninstall`). Uninstalling the
> stock app deletes its data: the saved server, the login and settings.
> Never run `tizen uninstall` or `vd_appuninstall` for `AprZAARz4r.Jellyfin`
> either.

The TV must be in Developer Mode with this host's IP as the developer host
(see `docs/build-package-deploy.md`). Run the update from the same pinned
image:

```sh
docker run --rm -it \
  -v "$PWD/artifacts:/artifacts" \
  --entrypoint bash \
  ghcr.io/georift/install-jellyfin-tizen@sha256:d872a8b7fdb8f9c52e8181a76d3f320fda585c0e059d65d800d2aadad27f0a66

# inside the container
sdb connect <tv-ip>
sdb devices                       # note the target name in the last column
cd /artifacts
tizen install -n Jellyfin-PauseFix.wgt -t <target>
sdb disconnect <tv-ip>
```

`tizen install` replaces the installed package with the same id and keeps its
data. There is no uninstall step, and there must not be one.

The new build has the same version (0.1.0) as the installed one. If the TV
refuses the update for that reason, or because of the author signature,
stop: do not uninstall to work around it.

Afterwards, check that the app opens without asking for the server or login,
then test the Pause key during playback (press Pause on the remote, or send `KEY_PAUSE`
from whatever network remote you use, and watch the screen, because a successful send does not prove the app acted).

**Rollback:** update in place the same way with the previously installed
stock `.wgt`. It has the same identity and author certificate.
