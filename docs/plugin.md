# The plugin

`scemu.clap` is the emulator as a CLAP instrument, one per model: every emulated machine appears in the host's
instrument list as a plugin of its own (`net.superctr.sound-carcass.sc88pro`, `...xv5080` and so on), each running
its own firmware on its own emulated board, with the player's editor as its window.

## Installing

The build makes `scemu.clap` beside the other tools (`-DSCEMU_BUILD_PLUGIN=OFF` leaves it out).  Put it where the
host looks: `~/.clap/` or `/usr/lib/clap/` on Linux, `%COMMONPROGRAMFILES%\CLAP` on Windows, `~/Library/Audio/Plug-Ins/CLAP/`
on macOS (where the build makes it a bundle, `scemu.clap/Contents/MacOS/scemu`).  A host that runs in a
sandbox (Flatpak) has to be allowed to see that folder and the ROMs.

The ROM sets are found as the player finds them (`roms.md`), from the player's settings (`~/.config/scemu/settings.conf`,
`%APPDATA%\scemu\settings.conf` on Windows) and `~/.mame/roms`; the MACHINE page's ROM SETS changes those settings for the
player and the plugin alike.  An instrument whose set is not there says so in its window and stays silent.

## What the host sees

- **The unit's outputs** as stereo ports, as many as its rear panel has, and the SD-90's audio inputs as input ports.
- **Its MIDI INs** as note ports taking MIDI (channel messages and sysex alike; CLAP note events become note on and
  off), and **its MIDI OUT** as a note port out: the answer to a data request, for instance, comes back as events.
  The input is paced at the cable's speed, as on the unit.
- **Parameters**: the volume (0 to 127, 64 the machine's own level, starting at its model's place:
  [the volume](volume.md)); the instrument map on the Sound Canvases (the song's own, or every part forced onto one
  map); active sensing on the MIDI OUT; the computer switch on USB, on the SD-80 and SD-90; the write protect of the
  DATA card, on the machines that take one.
- **State**: the project keeps the whole instrument: its settings (what a player's profile holds: the ROM set, the
  boards and cards, the parameters), the editor's view and storage, the battery memory, the card's contents and the
  whole machine.  A project reopens with the machine as it was saved; notes that were held are let go.  A state
  from another model is refused, and one that a later version cannot load boots from the saved memory instead.
  Expansion boards that have moved are found again by their contents.

The host may run at any rate; the plugin converts from the machine's own.  The machine loads when the host activates
the instrument or opens its window, and an offline render waits for it.

## The window

The window is the player's: the front panel and the editor's pages, worked the same way (`keybindings.md`).  It opens
at once and shows how far the machine has come while it loads.  The MACHINE page has the instrument's settings in
place of the player's profiles, with IMPORT PROFILE and EXPORT PROFILE to take a player's profile in or give one out;
the instrument's memory and cards are kept in the project, not in files.  There is no playlist and no audio page.
On Linux it is an X11 window, embedded in the host's; a Wayland host puts it through XWayland like any other
plugin's.

## Not there yet

A VST3 build.  The Windows build is made with mingw-w64 and renders under Wine as on Linux; its window has not been
tried.

## Audio Units on macOS

On macOS the build also makes `scemu.component`: the same instruments as Audio Units v2 (`aumu`), one component per
model, manufacturer `Scmu`, the subtypes listed in `SCEMU_AU_MODELS` in `CMakeLists.txt` (`SC8P` the SC-88Pro,
`S885` the SC-8850, ...).  Each one hosts its model's CLAP plugin, built into the same binary, so the machine, its
state and its window are the plugin's.  Put it in `~/Library/Audio/Plug-Ins/Components/` for a host that looks there.

A host can also load it without installing it, as XGMidi JamStation loads S-MU2000: `dlopen` the bundle's binary,
take `ScemuAUFactory` and `AudioComponentRegister` it for the subtypes it wants (under any manufacturer; the factory
looks at the type and the subtype only).  `ScemuAUModelCount()` and `ScemuAUModel(index, &subtype, &name, &title)`
list the models.

- **ROMs**: `SCEMU_ROMS` in the environment names the ROM sets' folder, before the settings' one.
- **MIDI**: to MIDI IN A.  AVAudioUnit's `scheduleMIDIEventBlock` does not carry its cable into an AUv2, so the
  private property 64001 (global, `UInt32`) sets the port the messages go to (1 for IN B); a MIDI 1.0 event list's
  message in a UMP group other than 0 goes to that group's port.  The machine's MIDI OUT is not passed on.
- **Ready**: the private property 64002 (global, `UInt32`, read-only) is 0 while the machine loads, 1 once it sounds,
  2 when its load failed (its ROMs not found, say). MIDI sent before 1 is lost, so a host waits for it.
- **Why it failed**: the private property 64003 (global, `CFStringRef` the caller releases, read-only) says why
  once 64002 is 2, as the window does: for a ROM set not found, the files it lacks (`No SC-88 ROM set in …: no …`).
  It is empty otherwise.
- **State**: `ClassInfo` (`fullState`) carries the plugin's whole state as `scemu-state`.
- **The window**: the CocoaUI view (`requestViewController`), the plugin's window.
- **Audio in** (sampling, the SD-90's inputs): only for a host that asks for it by setting the input scope's element
  count to 1.
- `SCEMU_AU_TRACE=1` prints each MIDI message the host hands over, with its port, on stderr.
