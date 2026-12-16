[[_TOC_]]

# Importing npm packages into the ITBD_Npm feed

`Import-NpmToAzureFeed.ps1` publishes npm packages to our Azure DevOps Artifacts feed. For every package it first checks whether `name@version` is already in the feed and runs `npm publish` only when it is missing, so it is safe to run the same import more than once.

| | |
|---|---|
| **Script** | `Azure/Import-NpmToAzureFeed.txt` in the [PowershellScripts](https://github.com/vinaunder/PowershellScripts) repository (rename to `.ps1` after downloading) |
| **Target feed** | `https://ado.nu.nspa.internal/Package%20Repository/_packaging/ITBD_Npm/npm/registry/` |
| **Runs on** | Windows PowerShell 5.1 or PowerShell 7+ |

---

## 1. Prerequisites

- **Node.js and npm** installed and on the `PATH` (`node -v` and `npm -v` must work).
- **tar** on the `PATH`. It ships with Windows 10/11 and Windows Server 2019+ (`tar --version`).
- **Feed permission:** your account needs the **Contributor** role (or higher) on the `ITBD_Npm` feed, otherwise `npm publish` returns 403.
- **A Personal Access Token (PAT)** with the **Packaging (Read & write)** scope, used in the `.npmrc` below.

---

## 2. Configure the .npmrc

npm needs to know the feed URL and how to authenticate. The script does **not** handle credentials itself: it relies on your `.npmrc`.

Two files are used:

| File | Location | Contains |
|---|---|---|
| Project `.npmrc` | The folder you run the script from (e.g. `C:\Users\<you>\source\NPMImport`) | Feed URL only, safe to share |
| User `.npmrc` | `%USERPROFILE%\.npmrc` | Your credentials, **never commit or share it** |

### 2.1 Project .npmrc

Create a file named `.npmrc` in the folder you run the script from:

```ini
registry=https://ado.nu.nspa.internal/Package%20Repository/_packaging/ITBD_Npm/npm/registry/
always-auth=true
```

> Keep `%20` in the URL exactly as shown. npm matches credentials against the URL text, so `Package Repository` with a space will not match.

### 2.2 Create a PAT

1. In Azure DevOps, open **User settings** (top right) → **Personal access tokens**.
2. Select **New Token**.
3. Give it a name (e.g. `npm-import`) and an expiry date.
4. Under **Scopes**, choose **Custom defined** → **Packaging** → **Read & write**.
5. Select **Create** and copy the token. It is shown only once.

### 2.3 Encode the PAT in Base64

npm expects the PAT Base64-encoded. In PowerShell:

```powershell
$pat = Read-Host "Paste your PAT"
[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pat))
```

Copy the output.

### 2.4 User .npmrc

Open (or create) `%USERPROFILE%\.npmrc` and add the block below. Replace `BASE64_PAT` with the value from step 2.3 (in all 4 places where it appears).

```ini
; begin auth token
//ado.nu.nspa.internal/Package%20Repository/_packaging/ITBD_Npm/npm/registry/:username=ITBD_Npm
//ado.nu.nspa.internal/Package%20Repository/_packaging/ITBD_Npm/npm/registry/:_password=BASE64_PAT
//ado.nu.nspa.internal/Package%20Repository/_packaging/ITBD_Npm/npm/registry/:email=npm requires email to be set but doesn't use the value
//ado.nu.nspa.internal/Package%20Repository/_packaging/ITBD_Npm/npm/:username=ITBD_Npm
//ado.nu.nspa.internal/Package%20Repository/_packaging/ITBD_Npm/npm/:_password=BASE64_PAT
//ado.nu.nspa.internal/Package%20Repository/_packaging/ITBD_Npm/npm/:email=npm requires email to be set but doesn't use the value
; end auth token
```

- `username` can be any value; Azure DevOps ignores it.
- `email` must be present but its value is not used.
- When the PAT expires, create a new one and repeat steps 2.3 and 2.4.

> **Alternative:** on Windows you can let a tool write the credentials for you:
> ```powershell
> npm install -g vsts-npm-auth --registry https://registry.npmjs.org --always-auth false
> vsts-npm-auth -config .npmrc
> ```
> It reads the project `.npmrc` and writes a token into `%USERPROFILE%\.npmrc`. These tokens expire, so run it again when you get 401 errors.

### 2.5 Test the configuration

From the folder with the project `.npmrc`:

```powershell
$registryUrl = "https://ado.nu.nspa.internal/Package%20Repository/_packaging/ITBD_Npm/npm/registry/"
npm view --no-provenance --registry=$registryUrl accepts
```

If package information is shown (or a clean `E404 Not Found` for a package not in the feed), authentication works. A `401` or `E401` means the user `.npmrc` is wrong or the PAT has expired.

---

## 3. Get the script

1. Download `Azure/Import-NpmToAzureFeed.txt` from the repository.
2. Rename it to `Import-NpmToAzureFeed.ps1`:
   ```powershell
   Rename-Item .\Import-NpmToAzureFeed.txt Import-NpmToAzureFeed.ps1
   ```
3. If PowerShell blocks it because it was downloaded:
   ```powershell
   Unblock-File .\Import-NpmToAzureFeed.ps1
   ```
   or run it with `powershell -ExecutionPolicy Bypass -File .\Import-NpmToAzureFeed.ps1 ...`.

Put the script in the same folder as the project `.npmrc` and **run it from that folder**, so npm finds the configuration.

---

## 4. How the script works

For each package the script:

1. Finds the package name and version.
   - For `.tgz` files it reads the `package.json` inside the archive (the file name is not trusted, so scoped packages like `@scope/name` work).
   - For a `package-lock.json` it reads every dependency (lockfile v1, v2 and v3), removing duplicates and skipping links, bundled packages and `file:` or `git` dependencies.
2. Runs `npm view <name>@<version>` against the feed.
   - Found → marked `[EXISTS]` and skipped.
   - Not found → continues.
3. Package-lock mode only: downloads the `.tgz` from the source registry with `npm pack` (default `https://registry.npmjs.org/`).
4. Runs `npm publish` against the feed.
   - Prerelease versions (e.g. `1.0.0-beta.1`) get `--tag prerelease`, because npm requires a tag for them.

Every npm command is run with `--no-provenance` and `--registry=<url>`. For scoped packages it also passes `--@scope:registry=<url>`, so a scope mapping in your `.npmrc` cannot send the request to another registry.

npm is started directly through `node` and `npm-cli.js` (not through `npm.ps1`), with no keyboard input and a time limit per command. This prevents the script from hanging.

---

## 5. Usage

```powershell
$feed = "https://ado.nu.nspa.internal/Package%20Repository/_packaging/ITBD_Npm/npm/registry/"
```

### Mode 1: a folder of .tgz files

```powershell
.\Import-NpmToAzureFeed.ps1 -TargetRegistry $feed -Folder C:\Users\<you>\source\NPMImport\libs -Recurse
```

### Mode 2: a package-lock.json

```powershell
.\Import-NpmToAzureFeed.ps1 -TargetRegistry $feed -PackageLock .\package-lock.json
```

Packages are downloaded from npmjs and published to the feed. Add `-ExcludeDev` to skip dev dependencies, or `-SourceRegistry <url>` to download from another registry.

### Mode 3: one or more .tgz files

```powershell
.\Import-NpmToAzureFeed.ps1 -TargetRegistry $feed -TgzPath .\libs\accepts-1.2.13.tgz
.\Import-NpmToAzureFeed.ps1 -TargetRegistry $feed -TgzPath .\a-1.0.0.tgz, .\b-2.0.0.tgz
```

### Dry run

Add `-WhatIf` to any command. The script checks the feed but publishes nothing.

### Parameters

| Parameter | Required | Default | Description |
|---|---|---|---|
| `-TargetRegistry` (alias `-Registry`) | Yes | | Feed URL packages are published to |
| `-Folder` (alias `-Directory`) | Mode 1 | | Folder with `.tgz` files |
| `-Recurse` | No | off | Mode 1: include subfolders |
| `-PackageLock` | Mode 2 | | Path to `package-lock.json` |
| `-SourceRegistry` | No | `https://registry.npmjs.org/` | Mode 2: registry packages are downloaded from |
| `-ExcludeDev` | No | off | Mode 2: skip `"dev": true` dependencies |
| `-TgzPath` | Mode 3 | | One or more `.tgz` files |
| `-PrereleaseTag` | No | `prerelease` | Tag used when publishing prerelease versions |
| `-NpmTimeoutSec` | No | `300` | Max seconds for each npm command |
| `-WhatIf` | No | | Dry run |

---

## 6. Output

```text
npm via: C:\Program Files\nodejs\node.exe C:\Program Files\nodejs\node_modules\npm\bin\npm-cli.js
Target feed    : https://ado.nu.nspa.internal/Package%20Repository/_packaging/ITBD_Npm/npm/registry/

1573 .tgz file(s) found in C:\Users\<you>\source\NPMImport\libs

-> accepts-1.2.13.tgz
     [20:41:02] reading package.json from the .tgz (tar)
     [20:41:02] package: accepts@1.2.13 - checking if it already exists in the feed
     [20:41:02] npm view accepts@1.2.13 version --json --no-provenance --registry=https://...
     [20:41:04] finished in 1.8s (exit 0)
  [EXISTS]    accepts@1.2.13
...

===== Summary =====
Published      : 120
AlreadyExisted : 1450
Failed         : 3

Failures:
  - some-package@1.0.0
```

- Grey lines show each step with a timestamp, so you can see where the script is.
- `[PUBLISHED]`: published now. `[EXISTS]`: already in the feed. `[FAILED]`: error, with the last lines of npm output.
- If anything fails, the script ends with exit code `1` (useful in pipelines). Rerunning it retries only what is still missing.

---

## 7. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `401` / `E401` / `Unable to authenticate` | User `.npmrc` missing or wrong, or PAT expired. Redo section 2.3–2.4. Check that you run the script from the folder with the project `.npmrc`. |
| `403` / `E403` | Your account is not a **Contributor** on the feed, or the PAT lacks **Packaging (Read & write)**. |
| `409 Conflict` / `cannot publish over` | The version already exists (or was deleted earlier: Azure Artifacts never accepts the same version twice). Counted as `[EXISTS]`. |
| `[EXISTS]` for a package that is not really in the feed | The feed has **upstream sources** (npmjs) enabled, so `npm view` finds it upstream. Disable upstreams during the import if you need a local copy. |
| `UNABLE_TO_GET_ISSUER_CERT_LOCALLY` / `SELF_SIGNED_CERT_IN_CHAIN` | Node does not trust the internal certificate. Set `cafile=C:\path\to\internal-ca.pem` in the user `.npmrc` or the environment variable `NODE_EXTRA_CA_CERTS`. |
| `TIMEOUT after 300 s` | A single npm command took too long (network or proxy). Check connectivity; raise the limit with `-NpmTimeoutSec 600`. |
| `A parameter cannot be found that matches parameter name ...` | Check the parameter names in section 5. |
| `running scripts is disabled on this system` | See section 3, step 3. |
