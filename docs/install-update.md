# Install or update OpenSkyDrive

OpenSkyDrive runs on Apple Silicon with macOS 14 or newer. Releases are previews. Check the version in the [Releases list](https://github.com/jakemoshel/opensky/releases), which includes prereleases. On GitHub, use **Watch → Custom → Releases** for email or GitHub notifications. Updates are manual.

## Build locally

This path needs Git, Apple's developer tools with Swift 6, and [uv](https://docs.astral.sh/uv/) or Python 3.11 or newer. Run `xcode-select --install` if you need Apple's Command Line Tools. Use an up-to-date Xcode toolchain if the available tools lack Swift 6. Use a local checkout in a stable location, preferably with a short path and no spaces.

```sh
git clone https://github.com/jakemoshel/opensky.git
cd opensky
git switch --detach v0.2.1
make app
codesign --verify --deep --strict app/build/OpenSkyDrive.app
open app/build/OpenSkyDrive.app
```

This builds and signs the app on your Mac. It needs no Apple Developer account. The first build can ask to create a local signing certificate in your login keychain. The app uses the checkout's Python environment, so keep the repository and its environment in place. Only install from one checkout at a time. `make app` registers the checkout's Python service after a successful build.

To **update a source install**, quit OpenSkyDrive once your current task finishes. Confirm `git status --short` is empty or save your local work on a branch. Download the release tags, switch to the new tag named on Releases, and run `make app` again. Open the same bundle path so macOS can reuse the existing grants when the signing identity stays the same. To go back, select your previous tag and rebuild.

```sh
git fetch origin --tags
git tag --list 'v*' --sort=-version:refname
```

## Install or update from a disk image

1. On the [official Releases page](https://github.com/jakemoshel/opensky/releases), open the preview you want. Download both `OpenSkyDrive.dmg` and `OpenSkyDrive.dmg.sha256` into the same folder. Keep the original filenames.
2. In Terminal, change to that folder and run `shasum -a 256 -c OpenSkyDrive.dmg.sha256`. Continue if it says `OpenSkyDrive.dmg: OK`. If the files differ, download both again from the same release.
3. Finish any running task and quit OpenSkyDrive. Open the image, then drag OpenSkyDrive to Applications. Finder offers to replace the existing copy on updates. Launch the copy from Applications.
4. The preview is ad hoc signed and unnotarized. If macOS shows an unidentified developer or verification warning, you can choose Apple's **System Settings → Privacy & Security → Open Anyway** for that app after attempting to launch it, if your Mac offers the option and you trust the download. Leave Gatekeeper enabled. If **Open Anyway** is unavailable, use the source build or contact your managed Mac administrator. Stop if macOS reports damage or malware. [Apple's guide to opening downloaded apps](https://support.apple.com/en-us/102445)
5. Review permissions in **Permissions…** if prompted. An update can need another approval, especially when switching between a locally signed source build and the downloaded image.

The image includes the Python service. Optional MLX decisions download separately through the [local model guide](local-mlx.md). An app bundle replacement leaves your existing settings and model caches in place. To roll back, quit and repeat the disk image steps with the previous release. Keep the last working image until the update is verified.

## If setup fails

- For a build error, include your macOS and Swift versions and the failing step. Run `make doctor` from a source checkout to check the local setup.
- If the app launches but cannot see or control the screen, check the grants for the actual copy of the app you opened. Some macOS permission changes require a relaunch.
- If the disk image opens but the app cannot connect to its Python service, report whether you used the disk image or a source build and include the app version and a short, redacted error.

Use [GitHub Issues](https://github.com/jakemoshel/opensky/issues) for install or update bugs and [CONTRIBUTING.md](../CONTRIBUTING.md) to send fixes.
