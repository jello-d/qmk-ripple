# qmk-ripple

A custom QMK RGB-matrix keyboard effect plus its host control, built for the
Drop CSTM65 but portable to any QMK board with a per-key RGB matrix.

The **ripple** effect: a steady solid base colour (blue) with a reactive
water-ripple highlight on keypress: the pressed key snaps to a second colour
(purple) at full brightness, and a delayed, fainter ring blooms on the
surrounding keys, all blending back to the base as it fades. Brightness stays
constant; the fade is a colour blend, not a dim.

Built because the CSTM65's stock firmware has no host-controllable RGB and no
"base + second colour" reactive effect. The CSTM65 port lives upstream (QMK and
vial-qmk `keyboards/drop/cstm65`: STM32F303, IS31FL3733, tinyuf2 bootloader ->
drag-and-drop `.uf2`), so none of this depends on the vendor.

## Layout

    setup.sh                  put the commands on PATH (no provisioner)
    bin/qmk-ripple            control + tuning (off/on, mode, set); no root
    bin/qmk-ripple-admin      build/flash/install/check; sometimes root
    bin/qmk-ripple-bootstrap  one-time setup for a virgin board
    lib/qmkripple.py          shared constants, protocol, defaults
    qmk/                the firmware: custom effect, host-control, keymap, build
    sim/                terminal simulator for tuning the effect
    leds/               per-keyboard LED position tables (QMK coord space)

## Three commands, split by blast radius

`bin/qmk-ripple` is the hot path: a screen-power daemon (e.g. `panel-power`)
runs it on every blank and unblank, so it is small, dependency-free, and has no
privileged code in it at all.

    qmk-ripple off | on              backlight (transient; see below)
    qmk-ripple status [--expect X]   is it lit RIGHT NOW? (reads the board)
    qmk-ripple mode flat | ripple    plain colour, or the reactive effect
    qmk-ripple show                  every parameter, with its range
    qmk-ripple get NAME
    qmk-ripple set NAME VALUE        live, RAM only
    qmk-ripple save                  commit the current values to EEPROM
    qmk-ripple reset                 back to the compiled-in defaults

The bootloader jump is NOT here: it is a flashing operation, and its byte has
teeth (see the collision table below), so the command that runs on every
screen blank must not be able to send it.

`off`/`on` are write-only and never wait for a reply, which is what keeps them
cheap enough for the blank path, but it also means they cannot tell you
whether they worked. `status` reads the LIVE matrix state back off the board,
so "did it take?" is answerable. `--expect on|off` turns that into an exit
code, which is what a verify hook branches on:

    qmk-ripple status --expect off || echo "still lit when it should be dark"

### Exit codes

They are a contract, not decoration: a caller that cannot tell these apart
will eventually report a failure as a no-op.

| code | meaning |
|------|---------|
| 0 | ok, including a match from `--expect` |
| 1 | an error, or `--expect` did not match (a FAULT) |
| 2 | no keyboard on the bus (benign; a caller may ignore it) |
| 3 | the firmware cannot answer (a GAP: could not check, not a failure) |
| 64 | usage error (`EX_USAGE`) |

64 exists because argparse's default is 2, which collided with "no keyboard":
an older deployed binary rejecting a new subcommand looked exactly like an
absent board, and a verify hook read it as benign and passed. Distinguishing a
gap (3, 64) from a fault (1) is the point, because reporting "I could not
check" as a failure trains people to ignore alerts, and the reverse hides
real breakage.

`bin/qmk-ripple-admin` is the rare half, allowed to be slow, chatty and
privileged:

    qmk-ripple-admin build [BOARD] [KEYMAP]  compile the firmware
    qmk-ripple-admin flash [FILE]            flash an update
    qmk-ripple-admin bootloader              jump to the flasher, no flash
    qmk-ripple-admin install                 udev access rule (sudo)
    qmk-ripple-admin check                   audit ([OK]/[WARN]/[FAIL] + code)
    qmk-ripple-admin selftest                round-trip + relight test (sudo)

`install` grants the session user the raw-HID node via a udev `uaccess` rule
(it is root-only otherwise), which is why routine control needs no root.

`bin/qmk-ripple-bootstrap` runs **once per physical keyboard** and then never
again. It is separate because it is the only part of the package that needs a
human to touch the hardware, and folding it into `flash` gave that command a
mode it needed exactly once:

    qmk-ripple-bootstrap          guided: install, build, flash, verify
    qmk-ripple-bootstrap --check  what state is this board in? (no changes)

Both other commands assume the firmware is already there and say so plainly
when it is not, rather than half-working.

`off` is **transient**: it lives in the MCU's RAM
(`rgb_matrix_disable_noeeprom`) and the firmware wipes it on any fresh USB
enumeration, so a reboot or replug always comes back lit even if nothing ever
sends `on`. That matters because a reboot is *not* a power cycle for a USB
port: the port holds 5V, the MCU never resets, and an earlier version of this
firmware came back dark with the session that owed it an `on` long gone.

## Tuning

Every knob the effect has is settable at runtime, so retuning the look needs
no reflash:

    qmk-ripple show
    PARAM     VALUE        RANGE              MEANING
    base      0000ff       000000 .. ffffff   steady base colour (hex rrggbb)
    hi        9400d3       000000 .. ffffff   ripple highlight colour
    spread    5            0 .. 1000          ms of delay per grid unit
    radius    26           0 .. 255           reach in grid units
    peak      0.33         0.01 .. 1          first-ring blend (halves out)
    fade      216          1 .. 5000          ms to blend back to base
    falloff   1            0.01 .. 10         time curve; >1 lingers
    keystep   13           1 .. 100           grid units per key
    mode      ripple       flat | ripple      plain colour, or reactive

A `set` is **transient**: it lands in RAM only, so sweeping a value costs no
flash wear and an experiment you dislike dies at the next power cycle. `save`
commits the current values to EEPROM; `reset` restores the compiled-in
defaults to RAM, and persisting that is another deliberate `save`.

    qmk-ripple set hi ff0066      # live, try it
    qmk-ripple set radius 40
    qmk-ripple save               # keep it
    qmk-ripple mode flat          # ripple off: just the base colour

Ranges are reported BY the firmware with every `get`, so the host never
carries a second copy that could drift. An out-of-range value is refused, not
silently clamped, because a quietly adjusted value would be a lie about what was
asked for.

## First flash (bootstrap)

**Most of this package only works after the first flash.** `off`, `on` and
the bootloader jump all speak the 0xFF60 raw-HID interface, which exists only
because the ripple firmware builds with `RAW_ENABLE`. A board on stock
firmware has nothing listening, so the first flash must be started by hand:

    qmk-ripple-bootstrap

It installs the udev rule, builds, tells you to double-tap the reset button,
waits for the UF2 drive, flashes, and verifies the board answers as ripple
firmware. After that the board speaks the protocol and every other command
works, including `qmk-ripple-admin flash`, which drives the jump itself.

The hands-on step is unavoidable, not a missing feature: a board with no
raw-HID interface cannot be *asked* to enter its bootloader, so the one flash
that matters most is the one no tool can start.

### 0xFF60 does not prove ripple is installed

0xFF60 is the *standard* QMK raw-HID usage page; VIA uses it too. So finding
that interface proves only that some raw-HID firmware is answering. The command
bytes collide, and not harmlessly:

| byte | ripple | VIA (`quantum/via.h`) |
|------|--------|------------------------|
| 0x01 | off | `id_get_protocol_version` (read) |
| 0x02 | on | `id_get_keyboard_value` (read) |
| 0x03 | bootloader | `id_set_keyboard_value` (**a write**) |

So the tools never send control bytes to a board just because the interface is
there. On an unconfirmed board, use `qmk-ripple-bootstrap`.

Everything added after those three bytes is namespaced behind a `0x52` prefix,
which VIA does not define: a v2 command aimed at a VIA board lands in its
`id_unhandled` branch and does nothing. That is also what makes identification
trustworthy: only this firmware answers `0x52 0x00` with the magic `RPL`, so
`qmk-ripple-admin check` can positively confirm the firmware instead of
guessing from the presence of an interface:

    [OK]   ripple firmware confirmed (protocol v1, config v1, 9 params)

An older ripple build echoes the command back without the magic, so it is
distinguishable from a current one rather than being mistaken for it.

## Firmware (`qmk/`)

`qmk/rgb_matrix_user.inc` is the custom `RGB_MATRIX_CUSTOM_USER` effect;
`qmk/hostctl.c` adds the raw-HID commands and a red bootloader indicator.
`qmk/build` assembles a keymap onto a (vial-)qmk tree and compiles it. See
`qmk/README.md` for wiring, build, and the flashing notes (DFU vs UF2, and the
EE_CLR-after-first-flash gotcha).

    qmk-ripple-admin build              # or, directly:
    VIAL_QMK=~/src/vial-qmk sh qmk/build drop/cstm65 ripple

Then `qmk-ripple-admin flash` (or `qmk-ripple-bootstrap` for a board that
does not run this firmware yet). Prefer either over copying the `.uf2` by
hand: the drive does not automount on a box with no automount daemon, and
mounting it the instant it appears races udisks. Both handle that.

## Simulator (`sim/ripple`)

Dependency-free 24-bit-colour terminal render against the real LED layout, so
the look is tuned with zero flashing. `ripple_intensity()` is the reference the
firmware effect ports verbatim, so tune here then mirror the constants.

    python3 sim/ripple            # demo: auto-typing (Ctrl-C quits)
    python3 sim/ripple --keys     # interactive; Tab blanks (screen-off)

The flags ARE the parameter names, in the units `qmk-ripple show` prints, and
the defaults are read from `qmk/ripple_config.h` rather than copied, so the
simulator and the firmware cannot disagree about what "default" means.

    python3 sim/ripple --from-board    start from what the board runs now
    python3 sim/ripple --emit-set      print the `qmk-ripple set` lines

which closes the loop: preview a look, then push it to the keyboard.

`ripple_intensity()` is still a hand-mirrored port of the C in
`rgb_matrix_user.inc`. Two languages, so the MATH cannot be shared the way the
values now are; that pairing is the one duplication left on purpose.

## Install

Standalone, no provisioner:

    sh setup.sh check          what is missing, system deps included
    sh setup.sh install        payload + links into ~/.local/bin (idempotent)
    qmk-ripple-admin install   the udev rule (the one privileged step)
    qmk-ripple-bootstrap       if this board has never run the firmware

`setup.sh check` verifies the payload, the links and the system deps;
`setup.sh uninstall` removes the links it owns plus the payload, leaving a
same-named command from elsewhere alone. `setup.sh deps` prints the system
deps (`share/deps`, the only list of them), which a provisioner installs.
`./setup.sh deps install` installs the missing ones (`test` or `optional`
for those scopes): it says what is needed and that it takes root, then runs
`sudo apt-get install`, and `install` does the same on a terminal before
placing anything.

### The payload tree

`install` copies the dirs the commands read into ONE payload and links `bin/`
into it:

    ~/.local/share/qmk-ripple/{bin,lib,qmk}   copies of this repo's tree
    ~/.local/bin/<cmd>  ->  ~/.local/share/qmk-ripple/bin/<cmd>

It is a COPY and not a link farm because, as a managed package, "this checkout"
is `~/.cache/tackup/pkgs/qmk-ripple`, a clone re-cloned on every sweep and
wiped on demand. Linking `~/.local/bin` straight at it means every command on
PATH dangles the next time it is wiped.

All three dirs are in the payload because the commands SELF-LOCATE by resolving
their own real path and reading siblings, so a link into the payload makes
`../lib` and `../qmk` the payload's own:

    lib/   every command imports lib/qmkripple.py
    qmk/   `qmk-ripple-admin build` runs `pkg_root()/qmk/build`, and
           `firmware_defaults()` reads `pkg_root()/qmk/ripple_config.h`

That invariant is why `bin`, `lib` and `qmk` have to live inside the one
payload, and it is what makes a checkout, a relocated install and a managed
deploy all work unchanged.

As a managed package this is the SAME path: tackup's `install_pkg_tree()`
delegates to `setup.sh install` when it is executable ("a package that ships
its own setup.sh OWNS its layout mapping"), passing `PREFIX`/`XDG_BIN_HOME`/
`XDG_DATA_HOME`, which this honours. So there is one install path, not two.
It stays non-privileged for that reason: the provisioner's package mode does
no sudo, so the udev rule is deliberately left to `qmk-ripple-admin install`,
which the provisioner runs separately.

`QMKRIPPLE_INSTALL_COPY=1` is the other mode and builds no payload: there the
`$PREFIX` tree (`/opt/qmk-ripple`) IS the payload, one level up, with real
files so a root-owned prefix can serve the greeter. See "Shared install" below.

### Device access: two grants, on purpose

`qmk-ripple-admin install` writes a udev rule that grants the raw-HID node
twice, because either grant alone leaves a hole:

    TAG+="uaccess"                    an ACL for the user of the ACTIVE SEAT
    GROUP="plugdev", MODE="0660"      seat-independent

`uaccess` is the natural fit for a desktop: it follows whoever logs in, and it
needs no group membership. But it is exactly wrong *before* a graphical login.
At the greeter, seat0 belongs to the greeter user, so the node does too:

    $ getfacl -p /dev/hidraw5          # at the greeter, nobody logged in
    user::rw-
    user:_greetd:rw-                   # and no entry for the desktop user

That matters because a screen-power daemon's sleep hooks typically run from
**system units** as the desktop user. With only `uaccess`, a suspend from the
greeter cannot turn the keyboard off at all, and nothing running as that user
can fix it from that state. The group grant closes it; `plugdev` because the
desktop user is normally already a member, so it costs no new membership and
no relogin. `ACCESS_GROUP` in `lib/qmkripple.py` is the one place to change it.

Note the scope this widens: any `plugdev` process can reach this vid:pid,
including the bootloader jump. That is the trust boundary `plugdev` already
implies on a single-user workstation, but it is a widening, and the rule says
so in its own comments rather than leaving it implicit.

A stale deployment reports itself healthy here, which is worth knowing:
`install` and `check` compare the installed rule against the `RULE_TEXT`
compiled into whichever binary runs them, so an out-of-date copy will say
"already current" about a rule it is no longer the authority on. If `check` is
green but behaviour disagrees, confirm the deployed version first.

`bin/` and `lib/` must stay siblings wherever the commands live, in the
checkout and inside the installed payload alike: every command locates
`lib/qmkripple.py` by resolving its own path *through* the PATH symlink, and
says so loudly if it is missing.

Anything calling this package needs a PATH that includes `~/.local/bin`. A
caller exec'd from a minimal environment (a compositor's lock hook, say) may
not have it, and the failure is silent: `command -v qmk-ripple` simply finds
nothing and the blank skips the keyboard.

## Development

    sh test/run          the whole suite; no keyboard needed
    sh test/<name>.t     one test

The suite is deliberately HARDWARE-FREE so a provisioner or CI can run it, and
it is built around the failures this package has actually shipped rather than
around coverage for its own sake. The recurring shape is TWO COPIES OF ONE
FACT, so most tests pin a host-side table against its firmware counterpart:

    protocol.t   wire offsets, subcommand ids, status codes, the magic
    params.t     parameter ids/ranges/get+set arms across all four copies
    defaults.t   the boot defaults, the x100 conversions, every codec
    firmware.t   jump path, relight gating, versioned save, struct vs EEPROM
    setup.t      user/system install modes, staleness, the shadow guard
    deps.t       the deps verb, the usage exit, the deps half of check
    placement.t  self-location through a publish, both udev grants
    cli.t        the exit-code contract callers branch on
    check.t      the audit's WARN-vs-FAIL exit contract, arm by arm
    device.t     the UF2 drive and hidraw interface picked among decoys
    keymap.t     the build prefers the repo keymap; default + declared keys
    conventions.t the shared house rules: 80 cols, tabs, indent steps,
                 naming, em-dashes, and that every shell file parses
    docs.t       that every test above is in this very table

What it CANNOT cover is the wire itself: the firmware only answers on a real
board, so these pin the host against the C SOURCE. Host and firmware could
still be consistently wrong together if the board is not flashed. That half is
`qmk-ripple-admin selftest`, which round-trips every parameter and proves the
relight, and needs the keyboard attached.

The harness refuses to pass a test that MODIFIED THE CHECKOUT. An install
fixture leaves symlinks pointing at the repo, and a later write through one
edits the real file, which happened: test/setup.t truncated
bin/qmk-ripple-admin to a single line on its first run.

An 80-column limit is also enforced by a tracked pre-commit hook (style.t
checks the whole tree; the hook checks the diff). Enable it once per clone:

    git config core.hooksPath .githooks

`style.t` also pins the naming and indentation conventions, and it derives what
to check rather than listing it: a file's language comes from its shebang if it
is EXECUTED and from its marker if it is LOADED, never from a hardcoded glob.
That matters because a hardcoded `*.sh` list stops finding a file the moment it
is correctly renamed, silently, while the suite keeps passing. Each derived
sweep therefore carries a floor on how much it found, so it cannot pass by
finding nothing.
