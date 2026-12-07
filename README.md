# Ruby4Lich5

The installer for [Lich5](https://github.com/elanthia-online/lich-5), the scripting proxy for
DragonRealms and GemStone IV.

Ruby4Lich5 sets up everything Lich needs in one step: Ruby 4, GTK3, the native gems Lich uses,
and the latest Lich5. You don't need Ruby already installed. On Windows the gems come prebuilt,
so you don't need a compiler either; an optional development toolchain (MSYS2/RIDK) is only
needed if you build or modify gems yourself. The macOS and Linux install script builds the
native gems with your system's compiler, and sets that up (on macOS, Apple's Command Line
Tools) if it's missing.

## Download

**[Latest release](https://github.com/elanthia-online/Ruby4Lich5/releases/latest)**

Supported platforms today:

- **Windows 11:** `Ruby4Lich5.exe`. It installs an x64 Ruby, which runs natively on x64 PCs
  and under x64 emulation on Windows 11 on ARM. Older Windows versions aren't supported.

- **macOS and Linux:** one command installs Ruby, Lich's gems and the latest Lich5:

  ```sh
  curl -fsSL https://ruby4lich5.elanthia.online/install.sh | bash
  ```

- **Windows from PowerShell (x64 and ARM64):** a one-command alternative to `Ruby4Lich5.exe`:

  ```powershell
  irm https://ruby4lich5.elanthia.online/install.ps1 | iex
  ```

  Options, upgrades and uninstalling: [Install scripts](https://github.com/elanthia-online/Ruby4Lich5/wiki/Install-Scripts).

Support for more platforms and architectures is planned; see the
[Roadmap](https://github.com/elanthia-online/Ruby4Lich5/wiki/Roadmap).

The Windows installer:

- Setup needs an internet connection: it downloads the latest Lich5 from GitHub.
- No administrator rights needed. It installs for the current user only.

Step-by-step instructions: [Installing Ruby4Lich5](https://github.com/elanthia-online/Ruby4Lich5/wiki/Installing-Ruby4Lich5).
Problems: [FAQ](https://github.com/elanthia-online/Ruby4Lich5/wiki/FAQ) and
[Troubleshooting for players](https://github.com/elanthia-online/Ruby4Lich5/wiki/Troubleshooting#for-players).

## Already running Lich?

Lich 5.24.0 and later on supported platforms check their gems at startup against the gem
manifest this repository publishes, and repair them if needed. See
[Lich startup gem check](https://github.com/elanthia-online/Ruby4Lich5/wiki/Lich-Startup-Gem-Check).

## Documentation

The [wiki](https://github.com/elanthia-online/Ruby4Lich5/wiki) explains how Ruby4Lich5 works:

| You are... | Start with |
|---|---|
| A player | [Installing](https://github.com/elanthia-online/Ruby4Lich5/wiki/Installing-Ruby4Lich5) · [Install scripts](https://github.com/elanthia-online/Ruby4Lich5/wiki/Install-Scripts) · [FAQ](https://github.com/elanthia-online/Ruby4Lich5/wiki/FAQ) |
| A lich-5 developer | [Architecture](https://github.com/elanthia-online/Ruby4Lich5/wiki/Architecture) · [Supported Lich clients](https://github.com/elanthia-online/Ruby4Lich5/wiki/Supported-Lich-Clients) |
| An administrator cutting a release | [Release runbook](https://github.com/elanthia-online/Ruby4Lich5/wiki/Release-Runbook) |
| A contributor | [Development and testing](https://github.com/elanthia-online/Ruby4Lich5/wiki/Development-and-Testing) · [Design decisions](https://github.com/elanthia-online/Ruby4Lich5/wiki/Design-Decisions) |

The documents in [`docs/`](docs) are authoritative for release procedure and package rules:
[`RELEASING.md`](docs/RELEASING.md), [`PLATFORM-GENESIS.md`](docs/PLATFORM-GENESIS.md),
[`PACKAGE-POLICY.md`](docs/PACKAGE-POLICY.md), [`RUBY-FLOORS.md`](docs/RUBY-FLOORS.md),
[`ACCEPTED-PACKAGE-REUSE.md`](docs/ACCEPTED-PACKAGE-REUSE.md).

## Reporting issues

Open an [issue](https://github.com/elanthia-online/Ruby4Lich5/issues) for installer or gem
problems. For Lich itself, use [lich-5 issues](https://github.com/elanthia-online/lich-5/issues).

## License

BSD 3-Clause, matching `lich-5` and the wider Elanthia Online ecosystem.
