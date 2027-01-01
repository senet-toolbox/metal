# metal

A CLI for the Zig web toolbox: scaffolds apps, runs a dev server with live
reload, builds releases, and adds packages.

Three frameworks share one command surface:

| framework | what it is |
| --- | --- |
| `vapor` | Zig → WebAssembly UI framework (frontend) |
| `reverb` | HTTP server (backend) |
| `canopy` | backend |

For `vapor`, `metal run` starts a dev server and a file watcher. A backend is
its own server: metal builds it, starts it, and starts it again after a change.

## Requirements

Zig 0.17. Run `metal doctor` to check the rest; `wasm-opt` and `brotli` are
needed only for `metal vapor release`.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/senet-toolbox/metal/main/install.sh | sh
```

macOS (Apple Silicon and Intel) and Linux (x86_64 and arm64). The script
picks the build for your machine, verifies its SHA-256 against the release's
`checksums.txt`, and installs to `~/.local/bin` — no sudo. If `metal` is
already on your PATH somewhere writable, it upgrades that copy in place.
When `~/.local/bin` is not on your PATH, it adds one line to your shell's
startup file (`.zshrc`, `.bashrc`/`.bash_profile`, fish's `config.fish`, or
`.profile`) so new terminals find `metal`.

| variable | effect |
| --- | --- |
| `METAL_VERSION=1.2.0` | install a specific release |
| `METAL_INSTALL_DIR=/usr/local/bin` | install elsewhere (run with sudo if it needs root) |
| `METAL_NO_MODIFY_PATH=1` | leave shell startup files alone |

`metal upgrade` replaces the metal you ran, wherever it is installed, with the
latest release (it says so if you are already on it). If that directory needs
root, it tells you to run `sudo metal upgrade`; a Homebrew install is left to
`brew upgrade metal`. `METAL_VERSION` works here too.

## Quick start

```bash
metal vapor create my-app
cd my-app
metal vapor run --open
```

`create` writes the project, then fetches vapor into it with
`zig fetch --save`, pinned to the vapor version this metal release's templates
are written against (`vapor_ref` in `src/main.zig`). The JS runtime comes from
that same vapor dependency — the app's build installs it next to the wasm as
`zig-out/bin/bundle.min.js` — so the two can never come from different
versions.

A server:

```bash
metal reverb create my-server
cd my-server
metal reverb run
```

It gets the reverb that metal itself is built and tested with, pinned in metal's
`build.zig.zon`.

Start from a complete app instead of an empty one, such as `notes` or
`task-board`:

```bash
metal vapor create my-board --example task-board
```

The apps are in [senet-toolbox/examples](https://github.com/senet-toolbox/examples),
and run at [senet.run/examples](https://senet.run/examples). Each metal release
takes them from one commit there (`examples_ref` in `src/examples.zig`), so you
get an app that was tested with the vapor it asks for.

Developing vapor itself? Point a new app at your checkout instead:

```bash
metal vapor create my-app --vapor-path ../vapor
```

To make a vapor that has no release yet the default for new apps, build metal
with its tag or commit: `zig build -Dvapor-ref=<commit>`.

## Commands

```
metal <framework> <command> [options]
```

| command | what it does |
| --- | --- |
| `create <name>` | scaffold a new project into `<name>/`; `--example <app>` starts from an example app |
| `run` | build, serve, watch, live-reload (backends: rebuild and restart) |
| `build` | build once |
| `release` | the site to deploy, in `release/` (see below); for a server, the program in `zig-out/bin/` |
| `add <package>` | `zig fetch --save` a known package |
| `update [version]` | move the app to a newer vapor or reverb (see below) |
| `gen <type> <Name>` | generate a source file from a template |
| `doctor` | check the toolchain |
| `clean` | remove `zig-out/`, `.zig-cache/` |
| `upgrade` | update metal itself |
| `version`, `help` | |

Both are also valid without a framework: `metal doctor`, `metal clean`,
`metal upgrade`, `metal version`, `metal help`.

Packages `metal vapor add` knows: `vapor`, `vaporize`, `opaque-ui`. `metal reverb
add` knows `reverb`, `reverb-auth`, `pg-orm`, `reverb-errors` and `claude-zig`,
and prints the two lines that your build.zig needs for it.

`metal vapor update`, in an app's folder, moves it to vapor's newest version; an
app that follows a branch gets that branch's newest commit. To move to a
certain one, name it: `metal vapor update 3.12.7`, or a branch or commit. An
app fixed to a bare commit has to be told once what to follow. It only changes
`build.zig.zon`, and never goes back to an older version unless you name it.
`metal reverb update` does the same for reverb, which has no versions yet: new
servers follow its `main` branch.

Gen types for vapor: `page`, `component`, `card`, `button`, `fetch` — each
file's header comment shows how to use it, and CI compiles all of them against
vapor. For reverb: `handler`, `crud`, `middleware`, `websocket`; `zig build test`
sends requests to them. Output goes to a directory chosen per type (`page` →
`src/routes/`, components → `src/components/`, `middleware` →
`src/middleware/`, the other server ones → `src/handlers/`) unless `--output`
says otherwise.

### Options

`run` / `build` / `release`:

| flag | effect |
| --- | --- |
| `-p, --port <n>` | port to serve on (default 5173) |
| `--host <addr>` | interface to bind (default `127.0.0.1`) |
| `--open` | open a browser on start |
| `-r, --release` | release build |
| `--target <name>` | reverb `build` and `release`: for another computer, like `x86_64-linux-musl` |
| `-g, --generate` | run the static generator |
| `-s, --static` | serve the prerendered `release/` output |
| `--ssg` | static site generation |
| `--mac` | vapor: the Mac app instead of the site (see below) |
| `--no-sign` | vapor `release --mac`: an app for this Mac only (see below) |

`gen`:

| flag | effect |
| --- | --- |
| `-o, --output <path>` | write here instead of the default directory |
| `-f, --force` | overwrite an existing file |
| `--dry-run` | print what would be written |
| `-q, --quiet` | suppress progress output |
| `-t, --template <name>` | pick a named template |

An explicit `--port` that is already in use is an error. A default port that is
in use falls back to the next free port and says so.

### Reloading the page

Every open tab of the app reloads after a build, also one in the background. A
note in the corner says when metal is building, when a build failed and the page
still shows the last one that worked, and when metal is not running. The page
reloads by itself once it is back.

### While it builds

Every build shows how long it has been running, how many of its steps are done
and what is being compiled, and says at the end how long it took:

```
⠹ Building 7.9 s  5/8 steps, compiling my-backend
✓ Built in 9.2 s
```

Where the output is not a terminal, as in CI, only the start and the end are
printed.

### The site to deploy

`metal vapor release` makes the site in `release/`, ready to upload: the wasm
built small, run through `wasm-opt` and `brotli` where those are installed, and
the files pages load under names that change with their contents. Add `-g` to
write every route's page as HTML too. vapor's README, under "Releasing", says
how long a host may cache what.

It is the `release` step in the app's `build.zig`, which new apps have. In an
app without one, `metal vapor release` only makes an optimized
`zig-out/release/vapor.wasm`, and says so.

### Quick rebuilds

`metal vapor run` keeps Zig running in the background. It rebuilds only what a
change touches, usually in a fraction of a second, and the page reloads. The
first build, and one after pressing `r`, starts from the beginning.

This needs Zig 0.17 and one line in the app's `build.zig`, after the wasm
`exe` is set up; new apps have it:

```zig
vapor_build.addDevOption(b, exe);
```

Without that line metal runs `zig build` after each change, as it does for
`--release`, `--static`, `--generate` and `--ssg`, for `--mac` and for
backends. To have that for every run, say so in `metal.zon`:

```zig
.{
    .quick_build = false,
}
```

### Mac apps

Experimental. `metal vapor run --mac` shows the same app in a Mac window, with
AppKit views and no browser. On each change it rebuilds, and swaps the window
once the build has succeeded; the app starts over, so what you typed into it
is gone. `metal vapor build --mac` only builds, into `zig-out/macos`, and
`metal vapor release --mac` makes the `.app` to share.

It needs a vapor with `addMacApp`, called in the app's `build.zig`; new apps
have that. "Running in a Mac window" in vapor's README has the lines to add to
an older app, and what does not work natively yet.

#### Releasing one

Other Macs open an app without a warning if a developer signed it and Apple
approved it. `metal vapor release --mac` does all of it:

1. builds the app and signs it with your certificate,
2. sends it to Apple's notary service, an automatic check that publishes nothing,
   and waits for the answer,
3. attaches the approval, asks macOS whether it accepts the app, and makes
   `zig-out/macos/My App-1.2.0.zip`.

It needs two things on this Mac, once, from a paid Apple Developer account.
Without them metal still builds the app, for this Mac, and says what is missing:

- A "Developer ID Application" certificate: Xcode > Settings > Accounts > Manage
  Certificates > **+**. Only the account holder can make one.
- A login for the notary service, with an app-specific password from
  account.apple.com. It stays in the keychain; metal never sees it:

  ```bash
  xcrun notarytool store-credentials metal --team-id TEAM123456 --apple-id you@example.com
  ```

`--no-sign` leaves both out. In `metal.zon` you can name another login, or the
certificate if this Mac has several:

```zig
.{
    .mac = .{
        .notary_profile = "my-login",
        .certificate = "Developer ID Application: Jane Doe (TEAM123456)",
    },
}
```

The app needs `.bundle` in its `addMacApp`, and a vapor with `-Dmac-sign`.

### Backends

A reverb or canopy app is its own server, so `metal reverb run` serves
nothing itself. It builds, starts the executable `zig build` installed into
`zig-out/bin`, and on each change rebuilds and restarts it. The server binds
its own port. It gets metal's `--port` in the `PORT` variable, which a new
server reads; `--host` doesn't apply to it. If
`zig-out/bin` holds more than one executable, name the server in
`metal.zon`:

```zig
.{
    .run_command = .{ "zig-out/bin/my-server" },
}
```

### Binding to the network

The dev server serves files from the project directory and has no
authentication, so it binds `127.0.0.1` by default. To reach it from another
device — a phone on the same wifi, say — opt in:

```bash
metal vapor run --host 0.0.0.0
```

Do that only on networks you trust.

## Configuration

Optional `metal.zon` in the project root:

```zig
.{
    .port = 5173,
    .host = "127.0.0.1",
}
```

Precedence is flag > `metal.zon` > default.

`.build_command = .{ "zig", "build", "-Dfoo" }` replaces the `zig build` of
`metal run`, for a site or a backend, the first time and after each change. It
also turns quick rebuilds off.

## Exit codes

| code | meaning |
| --- | --- |
| `0` | success |
| `1` | the command ran and failed |
| `2` | the invocation was wrong (unknown command, missing argument) |
| `130` | interrupted (Ctrl-C) |

So `metal vapor build && ./deploy.sh` does the right thing, and `metal doctor`
can gate a setup script.

## Development

```bash
zig build          # also runs `check`
zig build test     # unit tests, root is src/tests.zig
zig build check    # type-check every file, including code nothing calls
zig fmt --check build.zig src
```

`zig build check` exists because Zig analyses declarations lazily: a function
nothing calls is parsed but never type-checked, so `zig build` can pass while
whole functions are broken. `src/check.zig` references every public
declaration to force the analysis, and `build.zig` fails the step if a file
under `src/` is missing from that list.

`-Dcheck-linux=true` adds an x86_64-linux check target. It passes: loom has
an epoll backend and the file watcher uses inotify on Linux.

Release binaries cross-compile from one Mac for all four targets:

```bash
for t in aarch64-macos x86_64-macos x86_64-linux-musl aarch64-linux-musl; do
  zig build -Dtarget=$t -Doptimize=ReleaseSafe --prefix out/$t
done
```

Cross-targeting macOS needs the SDK; `build.zig` asks `xcrun --show-sdk-path`
for it, so this works from macOS but not from a Linux host.

Verifying the scaffold end to end, from nothing:

```bash
cd /tmp && rm -rf t && mkdir t && cd t
metal vapor create fresh && cd fresh && zig build && zig build -Dgenerate=true
cd .. && metal reverb create server && cd server && zig build test && metal reverb release
```

## Releasing

1. Tag a vapor release and set `vapor_ref` in `src/main.zig` to that tag, and
   `opaque_ref` to the opaque-ui that is on it.
   `"main"` is a development placeholder, and the release workflow refuses it.
   New servers get the reverb in `build.zig.zon`. To move that, run
   `zig fetch --save=reverb "git+https://github.com/senet-toolbox/reverb?ref=main#<commit>"`:
   `?ref=main` is what `metal reverb update` follows. Move reverb-auth and
   reverb-errors to the same commit, or an app has two reverbs.
2. Bump `.version` in `build.zig.zon` — the only place the version lives;
   `build.zig` passes it to the binary.
3. Commit, then `git tag v<version> && git push origin main --tags`.

`.github/workflows/release.yml` takes it from there: it checks the tag matches
`build.zig.zon`, runs the tests, cross-compiles all four targets from macOS
(stripped, ReleaseSafe), and publishes `metal-<version>-<os>-<arch>.tar.gz`
plus `checksums.txt` as a GitHub release, which is what `install.sh` downloads.

To try the installer against local builds, serve a directory of those
archives and run it with `METAL_DOWNLOAD_BASE=http://127.0.0.1:8000
METAL_VERSION=<version>`.

## License

MIT. See [LICENSE](LICENSE).
