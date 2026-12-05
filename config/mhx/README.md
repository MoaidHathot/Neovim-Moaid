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
This Windows profile uses the enabled feeds in `%APPDATA%/NuGet/NuGet.Config`,
including any registered local feed. `--add-source` keeps public NuGet v2 available
alongside them. The config file must exist; on Unix, point `nugetConfig` at your
user NuGet config instead. The `arguments` array comes before the package name:

```text
mhx Zakira.Replay -- --version
                 ↓
dotnet tool exec [MHX config/logging options] --no-http-cache --add-source https://www.nuget.org/api/v2/ Zakira.Replay -- --version
```

`--no-http-cache` asks NuGet to look up versions without using its HTTP cache;
already-downloaded tool packages can still be reused. To restore normal caching,
remove only `--no-http-cache`, leaving the v2 source in place. Other SDK flags can
go in the same array, one argument per string. Don't put `--` in this default
array: the separator on the command line still belongs between the package and
its own arguments. This setting doesn't select the bootstrap feed or change how
`mhx update` works. An explicitly selected profile or executable sidecar takes
precedence over this file; `MHX_HOME`, if set, overrides the XDG profile directory.

To exercise the install/update and fallback paths without changing your normal
install, run `./scripts/tests/Verify-MhxBootstrap.ps1 -SeedPackage <older-MHX.nupkg>`
from the dotfiles root. This integration check requires access to GitHub Releases.
