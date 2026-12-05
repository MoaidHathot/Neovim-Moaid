# MHX release helpers

`Install-Mhx.ps1` and `Register-Mhx.ps1` are unmodified copies from
[MoaidHathot/MHX v0.2.3](https://github.com/MoaidHathot/MHX/tree/v0.2.3/scripts),
distributed under the accompanying MIT license. The [dotfiles installer](../../Install-Mhx.ps1)
uses the former for its verified Native AOT fallback and the latter for Windows PATH
registration. Keeping them here lets a new machine bootstrap without an MHX checkout
or executing a script fetched at install time. The helper revision does not pin the
installed MHX version.
