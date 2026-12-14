# MHX in these dotfiles

From this checkout, run `./scripts/Install-Mhx.ps1` with PowerShell 7.4+, or apply
`configurations/configuration.dev.dsc.yaml` on Windows. The script installs the newest
**stable** MHX visible to your **configured NuGet feeds**, then runs that .NET tool's
`mhx update` to get the latest stable GitHub release. The proxy controls when a seed
version becomes visible; the script doesn't calculate an age or pin a version.
It resolves NuGet settings from the dotfiles checkout rather than the caller's project.
If several feeds are enabled, the SDK can use any of them. Pass `-NuGetConfig <path>`
with a proxy-only `NuGet.Config` if the bootstrap must use that feed exclusively.

An already installed global tool skips the seed install and goes straight to updating.
If the install or update fails (including a failed post-exit update helper), the script
downloads and verifies the standalone Native AOT release in its own directory. Use
`-NativeOnly` for that fallback directly. Windows registration puts the selected
directory first on user PATH; restart existing terminals and MCP hosts to pick it up.
Unix users should include the printed directory in their application PATH.

## Tool sources and default flags

`$XDG_CONFIG_HOME/mhx/mhx.mhx` applies to ordinary `mhx` launches, including MCP.
It looks tools up in the private local feed named by `PRIVATE_LOCAL_NUGET_FEED`
(set by `configuration.dev.dsc.yaml`) and in public NuGet v2. Both are passed with
`--source`, which replaces the feeds in your NuGet config, so the profile works
the same whether or not that config uses package source mapping. (`--add-source`
does not: the SDK rejects it whenever mapping is on.) The variable must be set;
a missing or not-yet-synced feed folder is skipped. The `sources` go first, then
the `arguments` array, then the package name:

```text
mhx Zakira.Replay -- --version
                 ↓
dotnet tool exec [MHX logging options] --source C:\nuget\local-feed --source https://www.nuget.org/api/v2/ --no-http-cache Zakira.Replay -- --version
```

`--no-http-cache` asks NuGet to look up versions without using its HTTP cache;
already-downloaded tool packages can still be reused. To restore normal caching,
remove only `--no-http-cache`, leaving the sources in place. Other SDK flags can
go in the same array, one argument per string. Don't put `--` in this default
array: the separator on the command line still belongs between the package and
its own arguments. This setting doesn't select the bootstrap feed or change how
`mhx update` works. An explicitly selected profile or executable sidecar takes
precedence over this file; `MHX_HOME`, if set, overrides the XDG profile directory.

To resolve a tool from the feeds in your NuGet config instead (for example the
approved proxy or a team feed), put `--mhx-profile mapped-feeds` before the package
name. That profile passes `%APPDATA%/NuGet/NuGet.Config` with `--configfile`, so its
sources and any package source mapping apply. It adds no sources, so NuGet v2 is
used only if that config lists it.

To exercise the install/update and fallback paths without changing your normal
install, run `./scripts/tests/Verify-MhxBootstrap.ps1 -SeedPackage <older-MHX.nupkg>`
from the dotfiles root. This integration check requires access to GitHub Releases.
