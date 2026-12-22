# Eject Helper

**macOS tells you a drive is still in use. It does not tell you what is using it. This does.**

![Eject Helper showing the programs holding a drive open](docs/screenshot.png)

When Finder says *"The disk wasn't ejected because one or more programs may be using it"*,
you get two choices: guess which app it is, or force eject and hope nothing was mid-write.

Eject Helper lists the programs actually holding the drive, shows which files each one has
open, tells you whether any of them are frozen, and lets you quit them and eject without
leaving the window.

## Download

> **A signed, notarized download is on the way.** Until it lands, build it yourself with the
> one command under [Building from source](#building-from-source). It takes a few seconds and
> needs only Xcode's command line tools.

Once released: grab the latest `.zip` from the [Releases page](../../releases), unzip it, and
drag **Eject Helper** to your Applications folder.

Requires macOS 14 (Sonoma) or later. Universal build - runs natively on Apple Silicon and Intel.

## What it tells you

Select a drive and it lists every program holding it open, each with:

- **The files it has open on that drive**, expandable, with a button to reveal each one in Finder.
- **Whether it is healthy or stuck**, which is usually the whole answer:

| Status | What it means |
| --- | --- |
| **Responding** | Alive and healthy. Quitting it normally will work. |
| **Stuck waiting on disk** | Blocked inside a read or write. This is the usual cause of a drive that will not eject. Quit is normally ignored, so use Force Quit. |
| **Not responding** | Spinning beachball. Its main thread is not answering. |
| **Suspended** | Stopped, and will not respond until something resumes it. |
| **Zombie** | Already exited, but its parent has not cleaned it up. |

- **Quit** and **Force Quit** buttons on each program.

If a normal eject fails, Eject Helper catches the exact process macOS blamed, tags it
**BLOCKING EJECT** in red, and moves it to the top of the list.

A program listed as *"Not reading any files - its working folder is on this volume"* is usually
just a Terminal or Finder window sitting in a folder on the drive. Move it elsewhere and the
drive will eject.

### Keyboard

| Shortcut | Action |
| --- | --- |
| ⌘Return | Eject |
| ⇧⌘E | Force Eject |
| ⌘R | Rescan |

## Force Eject can lose data

Force Eject unmounts the drive while programs are still using it. Anything they had not
finished writing is lost, and those programs may throw errors or hang. It is the right tool
when nothing else works, but try quitting the listed programs first. Eject Helper asks for
confirmation before it does this.

## Programs you cannot see without a password

`lsof` run as you only sees your own processes. Spotlight indexing (`mds`), Time Machine
(`backupd`), antivirus and backup tools run as **root** and stay invisible until you click
**Include System Processes**, which asks for your password and re-runs the scan as root.

Quitting a program owned by another user will also ask for your password.

## What it does and does not do

Worth knowing, since this app quits other people's processes:

- **No network access of any kind.** There is no networking code in it. No analytics, no
  telemetry, no update check, nothing phones home.
- **It runs four Apple tools**, and nothing else: `lsof` (open files), `ps` (process state),
  `diskutil` (unmount and eject), and `osascript` (only to show the standard macOS
  administrator prompt).
- **Administrator access** is requested only when you click *Include System Processes*, or quit
  a process belonging to another user. It uses the standard macOS authorisation dialog.
- **Accessibility permission** is optional. It is used for one thing: asking a suspected hung
  app a trivial question to see whether it answers, which is how beachball detection works.
  Skip it and you still get the kernel level status, which covers the disk related cases.
- **No kernel extension, no system extension, no login item, no background agent.** It does
  nothing while it is not running.

The whole app is a single Swift file, [`Sources/EjectHelper.swift`](Sources/EjectHelper.swift),
if you would rather read it than take the above on trust.

## Building from source

No Xcode project - just the Swift compiler:

```bash
./build.sh
```

That produces `build/Eject Helper.app` as a universal binary. If a *Developer ID Application*
certificate is in your keychain the script signs with it automatically, otherwise it falls back
to an ad-hoc signature, which is fine for running it on your own Mac.

The icon is generated rather than hand drawn. `Tools/make-icon.swift` draws it with CoreGraphics
at every size from 16px to 1024px, each at its own resolution rather than scaled down:

```bash
./Tools/build-icon.sh
```

See [RELEASING.md](RELEASING.md) for signing and notarization.

## Licence

MIT. See [LICENSE](LICENSE).
