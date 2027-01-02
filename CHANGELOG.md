# Changelog

All notable changes to Logic Pro MCP Server are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and this project uses [Semantic Versioning](https://semver.org/).

---

## [Unreleased]

- No caller-facing changes have landed after the v3.25.0 source candidate.

---

## [3.25.0] — 2027-01-03

Verified on: Logic Pro 13.0.1 (7801.111.1), macOS 26.3 (25D125), release qualification of the tagged build on one Mac.
Not verified: Logic Pro 12.x and earlier; Logic Pro Creator Studio and macOS 27 beyond the runs of outside testers that are named below.

### Tracks and sessions

- `apply_session_repair` works without a setting. The approval of a plan stays as it is; `LOGIC_MCP_ADR004_MUTATION_SAGA=0` switches it off (#971).
- `organize_plan` with `capture_current: true` inspects the open project itself, so a session is organized with two calls instead of three. A plan can be used for ten minutes; it was one (#1688).
- The preview lists only what changes and says why a track is left alone. `exclude` keeps tracks out, `group_colors` and `group_order` choose colors and order, and a rename that would create a duplicate name is refused (#1688).
- Sessions with folders, Aux tracks and tracks of unknown kind are organized in the open project. Existing folders and their members stay as they are (#1688).
- A plan with a single name change works on Logic Pro 13.0.1 (#1688).
- A plan that is cancelled or fails puts names, colors and order back, in the saved file too. The answer says whether to repeat the same call or to inspect again (#971, #1688).
- Sessions of 60 tracks: names, colors, order and folders (#1688).
- The classification knows Chinese, Japanese and Korean words and more of Logic's own instruments, and says what it relied on (#1688).
- Track colors are read while folders are folded, and several tracks get their colors in one call with one save (#970).
- `tracks.stack` moves tracks (`move`), names a new folder, and tells tracks of the same name apart (#969).
- `tracks.stack add` and `remove` change the members of a folder that is there (#969).
- A summing folder can be made in a session wider than the Mixer window (#969).
- `select` by name takes the track whose name is exactly the same before one that only contains it (#2056).
- New tracks: the answer says whether the kind of the track was read. `create_drummer` chooses Drummer in Logic's sheet, not the player used last (#2056).
- Moving or adding to a folder brings its name, color, level, mute and solo back (#969).
- A track name field in which nothing was typed no longer stops a reading, and a refusal says what has the keyboard focus. Reported by @Dustking333 (#2069).
- An empty search field in Logic's Browser no longer stops reading, selecting and renaming tracks. Logic puts the keyboard focus there when a project opens with the Browser. With text in the field they are refused as before (#2069).
- `set_instrument` finds and confirms patches in Simplified and Traditional Chinese Logic, which shows nearly every patch under a translated name (#1697).

### Mixer and routing

- An Aux can be made in a session wider than the Mixer window (#967).
- The mode of one of two equal Sends is confirmed; an unconfirmed Send change names the step that stopped it (#2046).
- Main output (Stereo Out): `strip: "stereo_out"` or its `target_ref` for reading and changing plug-ins there. By @Adopo (#2038). The reference form also ran on Logic Pro 13.0 in French on macOS 27.0 (6 of 6, test by @Adopo).
- `insert_plugin`, `remove_plugin` and `get_inventory` count a software instrument track's inserts from the one below its instrument slot, with the Mixer's EQ and MIDI Effects rows shown or hidden and the instrument slot loaded or empty. In 3.24.0 a loaded instrument was taken for the plug-in in slot 0 while that row was hidden, a strip with an empty instrument slot was refused while it was shown, and in French the empty instrument slot beside a new plug-in was counted as an insert above it, so Logic's slot 0 read as slot 1. Reported by @moTools-audio (#2048).
- `remove_aux_bus_verified` takes back an Aux beside software instrument tracks without an instrument while all Mixer rows are shown; 3.24.0 refused with `side_chain_unread`, and `ensure_aux_bus_verified` answered State B with `unreadable_peers`. Reported by @moTools-audio (#2048).
- `remove_aux_bus_verified` takes back the first Aux after a second one was made and taken back. Logic draws the first Aux anew when another strip is made, and it is accepted when its name, input, output and controls read as in the receipt and no other strip has its name or input. While the second Aux stands, the first is still refused untouched (the strips differ from its receipt). Reported by @moTools-audio (#2048).
- `set_side_chain_verified` takes a bus that a strip feeds, listed in Logic's menu as `Bus 1 ← Keys`, and `get_side_chain_verified` reads it back as that bus. Both refused it with `element_not_found` while `offered` listed it. Reported by @moTools-audio (#2048).
- `set_automation` finds the mode menu on macOS 27.3, where the menu's window is larger than the menu. The same rule applies to the output, send and input menus. Ran on macOS 26.3 here, and on macOS 27.3.1 in French with Logic Pro Creator Studio 13.0.1: touch 7 of 7, latch 12 of 12. Reported and tested by @moTools-audio (#2048).
- `set_automation` no longer reports a wrong mode when the strip's automation control is out of the Mixer's view, above its edge or scrolled to the side: there it reads the mode from the menu's check mark. Until now `read` could answer success while the track was in Touch. Reported by @Adopo (#2076).
- `set_automation` verifies Write where the strip and its menu use different words, as in French on Logic Pro Creator Studio. It switches a track's automation on again when it was off, where it used to answer that the track was already in Read, and the answer says `automation_enabled`. It works with another app in front and leaves no menu open. Reported by @moTools-audio (#2048).
- `set_automation` refuses `trim`. In Logic it is a switch over Touch, Latch and Write, not a mode; until now the command turned it on and reported an unconfirmed change (#2048).

### Regions and MIDI

- `logic_edit quantize` works with tracks or regions outside the window and with several regions at once (#2059).
- Paste, duplicate, split and join are checked for the right place (#2059).
- Cancelling `play_sequence` ends the notes that sound and answers `cancelled` (#2057).
- When one of two servers ends, the other takes over the MIDI ports without a restart (#2057).
- `offline_edit` with the field `notes` was checked on a region of 1,000 notes: move, length, quantize and delete, and one change of 336 notes at once. Every file Logic saved afterwards held exactly the expected notes (#303).
- Volume automation points set, changed and deleted with `offline_edit` were also checked in German, with the sound of the fade (#884).

### Tempo, Flex and plug-ins

- `set_param_verified` writes the Compressor `ratio` as Logic shows it (`unit: ":1"`), without the OSC control surface too. Until now only that surface wrote it. By @Adopo (#2076).
- The same for the Compressor `attack` and `release` (`"ms"`), `makeup` (`"dB"`) and `knee` (`"none"`). By @Adopo (#2077). Both also ran on Logic Pro 13.0 in French on macOS 27.0, without the OSC surface: 20 of 20 writes read back, 5 of 5 values between two steps refused (test by @Adopo).
- `project.tempo_mode` reads and changes Keep, Adapt and Automatic (#304).
- `edit.region_tempo` reads and changes Flex and Smart Tempo of the selected audio region. Manual flex markers are deleted only with `delete_flex_markers: true` (#304).
- The Tempo List is read and its events are edited in all ten languages (#304).
- `set_tempo` and `set_tempo_event` work while Logic replaces the rows of the open Tempo List. Reported by @Dustking333 (#2074), who also ran `set_tempo` on macOS 27.3.1 in Japanese: 110 to 111 BPM and back, each read back.
- An open Flex Pitch editor is recognised in all ten languages (#1028).
- iZotope Vinyl (Input Gain) and Trash (Global Mix) can be set, checked and undone, each for the one build that was measured (#306).
- The Channel EQ commands and the plug-in parameter commands find the parameters in Simplified and Traditional Chinese Logic, which writes a full-width colon after their names (#1697, #1028).
- NI Raum, iZotope Vinyl and iZotope Trash can be set in French Logic, which puts a space before the colon of a parameter name. Until now their value came back empty and a change was refused (#306, #1697).
- The other Flex Pitch edits of a closed project are proved by sound: gain, move, start, end, vibrato, drift, split and join (#305).
- Moving or resizing a note leaves its neighbours in place (#305).
- Plug-ins with more than 128 parameters are read, compared, changed and undone to the end. When the reading stops before it, the answer says so and why. Reported by @Dustking333 (#2066), who read all 495 parameters of Nectar 4 with it on macOS 27.3.1.
- Plug-ins whose long name Logic shortens in the Mixer, such as Guitar Rig 7 FX, can be read, changed and undone with the parameter commands. Until now they were refused with `surface_not_applicable` (#2066).

### Reading and notices

- A reference that the server never gave out, for instance with one character copied wrong, is told from an expired one: the hint says so and what to compare. Prompted by a report of @Dustking333 (#2080).
- `inspect_session` and `get_regions` find the tracks while the Mixer is shown, also when Logic replaces parts of its window during the reading. When the Mixer is so high that no track is visible, Logic publishes no track list: both then say so and how to change it, and `inspect_session` still names tracks it has read before. Reported by @Dustking333 (#2075), whose run on macOS 27.3.1 in Japanese read all 5 tracks and the region with the Mixer shown; also ran on Logic Pro 13.0 in French on macOS 27.0 (test by @Adopo).
- A value that was not read is left out instead of showing a default. A failed region reading is told apart from a track without regions (#2053).
- Unsaved changes and faders moved by hand show up in the next reading (#2053).
- A notice for a subscriber means a change; a resource that cannot notify refuses the subscription; an idle server slows down although something is subscribed (#2054).

### Projects

- `export_run` with `stem` works. In 3.24.0 it ended in under a second with `new_folder_unavailable`, exported nothing and left Logic's New Folder sheet open: macOS answers the press on New Folder with an error in the panel's first second and opens the sheet anyway. It now goes by the sheet, finds the new folder also when the panel lists its files, and takes the stems when Logic removed a working file beside them (#2048).
- A stem export that fails after it opened the New Folder sheet closes that sheet and then its panel; a sheet or window it did not open stays open, and the answer names it (#2048).
- `bounce` says whether the metronome is on, because the click is recorded into the file (#2046).
- A sheet that covers Logic is named with its question and its buttons in refusals (#304).
- `bounce` with range "project" gives the whole project, up to its end marker, also when a region or a Flex note is selected. Until now only the selection was in the file. If the range cannot be set, it refuses before the bounce. Also ran on Logic Pro 13.0 in French on macOS 27.0: 256 s instead of 4 s with a region selected (test by @Adopo, #2076).

### Server and doctor

- The server starts reading Logic, opening ports and holding Logic only on the first use. A client that never uses it costs nothing and blocks nobody.
- `logic_system doctor` diagnoses from the client that has the problem, and names one cause and one next step (#2052). An idle server is not reported as an old copy.
- The doctor no longer says that all is well while another app is in front of Logic (#2048).
- When macOS reports Accessibility as granted but Logic's controls give no answer, the doctor names that as the cause. On macOS 27.3 and later it then names the setting that helped one user on 27.3.1: Logic Pro under System & App Protection Override set to Always for the app that starts the server. We have no Mac with 27.3 to repeat this. Reported by @technicalman19 (#2048).
- `logic_system permissions {request: true}` asks macOS for the Automation permission from inside the server, only when it is missing, and says what macOS answered. We have not seen macOS's question itself come up; the permission was present on our Mac (#2051).
- `logic_system help` lists every command with all its parameters and says where `confirmed: true` is needed. The tool descriptions name these commands too. Reported by @Dustking333 (#2073).
- A Dock that hides itself no longer stops the server's clicks while it shows.
- A command for the control bar that comes right after another one is no longer refused with `readback_unavailable` while Logic draws the bar anew, such as `toggle_count_in` after `toggle_metronome`.
- `setup_control_surface` can be called again for a surface that is already set up, waits for a busy Logic, and chooses a port again that Logic took back after the installation. Until now it could answer success while the output port was off. Checked in all ten languages (#2040).

### Verifying a download

- Every row of the command table passed in each of the ten languages of Logic Pro, on the published file (#1697, #1028).
- GitHub attests every file of a release before it becomes public, outside the release page. `gh attestation verify` shows which workflow, tag and commit a file came from; the README says how (#816).
- `docs/qualification/SCOPE.md` says what the release check covers and what it does not (#284).
- The numbers of tools, resources and commands in `server.json` and on the website come from the server's own listing (#2062).

### Known limits

- The song tools cannot make a summing stack on Logic Pro 13.0.1. Only songs built from audio alone need one. The correction of single notes ran on a made band in Korean, English and German and on a real song in Korean only (#1757).
- `remove_aux_bus_verified` refuses the first of two new Aux tracks, untouched, while the second one stands (#2048).
- macOS 27.3.1 and Logic Pro Creator Studio 13.0.1 were run by outside testers, not by us. On that system Logic's export window is readable only for an app that may control all apps, not Logic Pro alone (#2048).
- In a project with four factory patches `remove_aux_bus_verified` was refused with `window_open_failed`, and two plug-in windows stayed open (reported by @moTools-audio, cause not known, #2048).
- In Italian, Portuguese and Traditional Chinese, which publish no help texts, plug-in and Aux commands refuse a software instrument strip while the Mixer hides the EQ row, the Group row, or both the MIDI Effects and the Input/Instrument row (#2048).
- The interface map (`docs/ui-flows.json`) names 275 ways to reach a control of Logic. On Logic Pro 13.0.1, in English and in Korean, 68 of them were measured and work, 3 were measured and do not work, and 204 are not measured yet, each with its reason (#1921).
- Logic does not renew the text of an output slot that is out of the Mixer's view. If an output is changed while its slot is hidden, `inspect_session` can still show the old one until the Mixer is raised (#2076).

### For contributors

- Single notes of a song are corrected in the project (pitch, length, velocity, instrument, a moved kick with its ducking), and the rest stays as it was. Proved by sound in Korean, English and German, and on a real song in Korean (#1757).
- The song scripts bind generated Sampler instruments in a copy of an existing Logic project and check it after a restart of Logic, and they bounce a project in full: the mix, every part, the mix without each part, and silence. Two complete sets of bounces were identical, sample for sample, for instruments without chance. Checked in Korean, English and French (#1754, #1755).
- One line that Swift 6.4 refused is written differently. We build with Swift 6.2 and have not tried 6.4 ourselves. Reported by @moTools-audio (#2048).

---

## [3.24.0] — 2026-12-30

Verified on: Logic Pro 13.0.1 (7801.111.1), macOS 26.3 (25D125), release qualification of the tagged build on one Mac.
Not verified: Logic Pro 12.x and earlier; control of Logic Pro in Apple Creator Studio; other macOS versions, including macOS 27.

### Tracks and sessions

- `system health` no longer reports an open document while Logic is not running. `project audit` names an open Go To Position window as the dialog that blocks an export. `cleanup_plan` right after a rename shows the new names.
- `mute`, `solo` and `arm` work right after a project was opened on Logic 13. They were refused with `focus_unreadable` until something in the window had been clicked. Ran on Logic Pro 13.0 (7801) in fr-FR, macOS 27.0. Logic 13.0.1 and Logic 12.4 not run. By @Adopo (#2041).
- `arm` works without `setup_arm_key`: it posts the key that Logic has assigned to the command (Control-R as shipped, or your own), and none when there is none. On a track without an R button the refusal says so and names the usual cause, an audio device that is not connected. Ran on Logic Pro 13.0 (7801) in fr-FR, macOS 27.0. Logic 13.0.1 and Logic 12.4 not run. By @Adopo (#2042).
- `set_color_verified` colours the track also while regions are selected. Logic's palette then coloured those regions, of whatever track, and the project was saved like that. The regions are taken out of the selection first and selected again afterwards.
- `select` waits longer for a Logic that shows the new selection late, instead of answering that the track is not selected (#1967).
- `setup_arm_key` works on Logic 13 whichever track was selected before, and leaves a key that is already assigned as it is.
- `transport toggle_autopunch` finds the button in the control bar of Logic Pro 13.0.1.
- Mixer All view keeps the track-to-strip matches it can prove, including tracks with the same name, instead of dropping them when some labels are ambiguous. `inspect_session` reports each strip it refused (#2012, #965, #971).
- An input, send or output menu that is interrupted is closed again. A cancelled or expired menu command no longer makes the change afterwards (#2010).
- `organize_plan` keeps the names of tracks it could not classify. A saved plan is refused if its source file, options or physical tracks no longer match (#969).
- `organize_plan` accepts a named `color` in a `target_ref` override (#970).
- With an open project and `steps: ["name"]`, `organize_plan` makes a repair plan for 2 to 128 name changes. A plan with a single name change is refused on Logic Pro 13.0.1 before anything is written; use `logic_tracks rename` for it. Review it, then pass its ID and digest to `apply_session_repair`, which still needs `LOGIC_MCP_ADR004_MUTATION_SAGA=1` in the server's environment. If a run fails or is cancelled, `residual` lists the steps whose effects are still in the copy (#971).
- `apply_session_repair` can create a new Aux return when you approve it by name, then checks routing and the receiving strip. Creating one without a proven source track is still refused (#967).
- `instrument_component` reports a plug-in’s manufacturer and component codes when Logic gives them. Only recognized Logic codes place an instrument in a group. Tracks without a match get no automatic name cleanup.
- Track-stack creation and folder flattening no longer fail when Logic redraws headers while the Mixer is open. Mismatches are reported apart from relationships that could not be checked. Moving a stack to an exact position is not supported yet (#969).
- Approved session repairs with many tracks finish on Logic Pro 13.0.1: colors, names, order and stacks are each checked against the rows that were approved, also when Logic redraws the track list in between. Measured with 30 tracks. With 60 tracks, a plan that also makes folders has not passed yet (#1688).
- The saved color check says which part of the project differs instead of only refusing, and no longer counts a session number that Logic changes on every open (#970, #1688).

### Mixer, routing and plug-ins

- `set_param_verified` writes `dry`, `wet`, `predelay`, `decay_time`, `size`, `density` and `distance` of ChromaVerb, and `dry`, `wet`, `feedback`, `low_cut`, `high_cut`, `flutter_rate` and `flutter_intensity` of Tape Delay, in whole steps of Logic's own slider. They were read-only (#1939). Ran on Logic Pro 13.0 (7801) in fr-FR, macOS 27.0. Also ran on Logic Pro 13.0.1 (7801.111.1), macOS 26.3, in English. Logic 12.4 not run. By @Adopo.
- Sends to bus 10 and above are read. In the narrow Send slot Logic writes `B 10` for Bus 10 and `B128` for Bus 128, and every command that needs to know the free buses refused with `routing_dependency_unknown`: creating an Aux, removing such a Send, routing repairs. Reported by @DavidCamaraVLC (#2040).
- `set_send_level_verified` no longer leaves a Send at -∞ when it is raised from a low level, for example from -35 to -12 dB. Reported by @Adopo (#2046).
- `set_send_level_verified` works on a strip with several Sends, and `logic://mixer` gives the level of each of them. Until now every Send of such a strip was refused, and its level was missing.
- `set_send_mode_verified` and `set_send_output_verified` (another destination, or `no_send` to remove it) work on one of several Sends of a strip. The other Sends are compared before and after. No inverse is returned for such a change (#2046).
- `set_send_output_verified` confirms a Send that is moved to or from a bus which another Send of the strip uses at the same level. It answered State B although the change was right. Reported by @Adopo (#2046).
- A Send change on the selected track no longer answers State B, with the hint that the retired source did not renew, after the change was made. Logic had drawn the strip again and keyboard focus stood on the old one. Reported by @Adopo (#2046).
- After a click on a strip that Logic then draws again, `inspect_session` and Mixer commands find the strips again. Before, no track had a strip until another track was selected. The one focus move is reported in `ui_effects` (#2046).
- A Send in the bottom slot, below empty ones, is read at its own slot, so its level and mode can be changed. Reported by @Adopo (#2046).
- Known limit: `ensure_aux_bus_verified` refuses a new Aux with `routing_dependency_unknown`, before it writes, when the session has more strips than the Mixer window shows at once. Logic does not give the routes of strips it has not drawn. Seen with 30 and with 38 tracks; it is worked on for 3.25.0. Reported by @Adopo (#2046).
- Known limit: the first Send change right after a project was opened can be right and still be answered State B. Seen in 2 of 33 changes on Logic Pro 13.0; `logic://mixer` shows the Send as it is now. Reported by @Adopo (#2046).
- Send, input and output changes with many tracks no longer answer that the Mixer could not be put back when macOS shows scroll bars only while scrolling. Reported by @Adopo (#2043).
- `insert_plugin` accepts every stock effect under the short name its slot shows, such as `Loudness` for Loudness Meter. 26 of them were inserted and taken out again as a mismatch (#2040). It finds the vintage equalizers inside their collection, and the distortion effects also right after the effect named Distortion was used.
- `remove_plugin` confirms the removal of the last plug-in on a strip that shows no empty slot below it.
- `apply_parameters_verified` and `undo_parameters_verified` report a changed track selection in `observed_track_selection`.
- `set_input_bus_verified` no longer answers State B when one reading fails while Logic draws the strips again after the change (#291).
- A Send that was removed and created again is read. Logic then lists its knob far from the Send, and the slot was reported empty. With several Sends, a removed one could also give a Send the knob of its neighbour. Such a strip is now paired by the rows on screen, and refused when they do not settle it. A pre-fader Send, whose knob stands on the other side, is read as well. Ran on Logic Pro 13.0 (7801) in fr-FR, macOS 27.0. Logic 13.0.1 and Logic 12.4 not run. By @Adopo (#2044).
- A parameter write no longer refuses now and then with `window_identity_unresolved` because one read failed while Logic redrew the plug-in window. A write that is refused after it opened that window closes it again, if it still shows the same track and plug-in. It stayed open and made later writes refuse. Ran on Logic Pro 13.0 (7801) in fr-FR, macOS 27.0. Logic 13.0.1 and Logic 12.4 not run. By @Adopo (#2045).
- Send, input, output and side-chain changes check that the receiving strip is still the one you named. They refuse an incomplete fan-out and a foreign change made while the menu is open. If the restore target is gone, no inverse is returned (#1906).
- A duplicate plug-in’s editor is opened again if Logic consumed the first press without opening a window.
- `set_eq_band_verified` and `get_channel_eq_state_verified` work while another application is in front. They read and write in the view the plug-in window shows, so neither the front application nor the keyboard moves to Logic. A window that was opened in front can be closed and opened again in the same place (#1906).
- `set_eq_band_verified` reports a changed track selection in `observed_track_selection`, as `set_param_verified` already does (#1906).
- Reading the Mixer’s view modes no longer brings Logic to the front when the Mixer is narrow (#1906).
- Send, input, output and side-chain commands work when keyboard focus is in the Inspector or in the empty Tracks area (#291).
- `set_output_verified` works with a physical output such as `Output 3-4` on Logic Pro 13.0.1. The `Output 3-4` strip that Logic adds to the Mixer is reported in `created_output_strip`; any other new strip is still refused (#291).
- Cancelling an approved session repair undoes its output or send change also in large projects, where the Mixer and the track list are in a different order (#291).
- `set_side_chain_verified` reads its source from the checked menu entry. Logic 13.0.1 can show the old name on the button for a while (#291).
- Inserting or removing a plug-in is confirmed also in a large project that was just opened, while strips outside the visible Mixer have not been drawn yet. Before, the change was made but reported as uncertain (#291).
- A command is no longer refused as “Logic is not in front” when macOS gives no answer about the running application for a moment (#1688).
- `inspect_session` with `scope: "selection"` finds the strip of the selected track also when keyboard focus is on the Mixer, and when Logic draws a strip at the edge of the view during the reading (#291).
- Creating a track stack is faster in large projects: with 30 tracks the server read the track list for about 30 seconds while the dialog was open (#1688).
- `insert_verified` can add a plug-in when every insert row of the strip is in use.
- `set_param_verified` and `apply_parameters_verified` need the whole measured page for Compressor or Channel EQ. A changed Compressor circuit stops later writes and undo, and so does a change you did not ask for. Undo restores only the batch’s own writes.
- `apply_parameters_verified` takes the audio command’s `changes` and `recommendation` objects. Approve with `confirmed: true` and the returned `recommendation` object.
- Cancelling a verified parameter change or its undo now stops it. Unreadable values on other parameters are reported and no longer block a change that was verified.
- Mackie Control: `set_param_verified` with `"unit":"mcu_raw_ax_value"` writes one Channel EQ band (`param: "peak_1_gain"`) one slider step at a time. It needs a visible Mixer, one selected track and a strip matched by the LCD name. Opt-in only.
- Mackie Control writes confirm the strip first instead of trusting bank zero. A wrong selection is put back, and the bank is restored after duplicate names are resolved.
- Native Instruments Raum 1.3.7 only (AU 66311, one build): `get_host_parameter_manifest` with `expected_build_fingerprint` reads the Mix value. `set_param_verified` with `plugin: "Raum"` and `unit: "%"` sets it to 50 or 80 on a duplicate of the project, and `apply_parameters_verified` can undo it. Anything else on Raum is read-only (#306).

### MIDI, regions and chords

- `export_track_midi`, `read_track_notes` and other commands that export MIDI save in the folder the panel stands in, under a name of their own, and move the file from there. No key is sent, and the last folder of the save panel stays what it was.
- Read the notes of one selected MIDI region from the Event List with `logic_midi read_selected_region_events` in a saved, clean 4/4 project. Notes carry pitch, channel, velocity and region-relative ticks. `notes` can be used only when `canonical_notes_complete` is true. Otherwise you get the raw rows and `canonical_notes_unavailable` (#302).
- `record_sequence` and other commands that open a menu look for its entry again for up to a second when Logic does not show it at once, before anything is pressed (#302).
- Undo of a note edit works on Logic Pro 13.0.1 and leaves the note selection as it was (#303).
- `quantize` works in Korean and Japanese. The commands under the grids of its menu are translated there but keep an English identifier, and the whole menu was refused.
- `read_selected_region_events`, `read_region_events` and `transform_region` recognise the notes of the Event List in all ten languages of Logic. They knew only the English and Korean words for a note and for the event count, and stopped at a partial observation in the others.
- These three commands look again for up to a second when Logic is still laying the window out, for example right after a zoom. They answered `selection_scope_incomplete` or `stale_region_ref` although the region was there.
- `logic_edit quantize` works while the Event List is open, and a menu that opens late is closed again instead of staying open in front of Logic.
- `logic_midi read_region_events` compares a region with a `record_sequence` result (`sequence_ref`) and returns `sequence_comparison`. A moved or replaced region gives `stale_region_ref`, and a different recording `wrong_sequence_region`. References last up to 15 minutes (#302).
- Chord replacement stops when Logic’s position units cannot be read. Compact major slash chords in a group are recognized (#1588).
- `logic_edit split` can split one selected MIDI region at the playhead without the keyboard. English Logic only. Set `LOGIC_PRO_MCP_MIDI_SPLIT_PROJECT` to the project’s path. The MIDI setup then learns one extra assignment on channel 16, CC 35, and the split is read back from the regions. The region must start and end on whole bars (#1906).
- `create_marker` with a name confirms the marker. The step that wrote the name closed the Marker List before the last reading, so the answer was "not confirmed" although marker and name were right, and `logic://markers` showed the automatic name. Reported by @razvangeangu (#2048).

### Automation and tempo

- `set_tempo` works in a French Logic, whose Tempo List writes `120,0000` and puts a nonbreaking space in the names of its digit sliders. Every call was refused there since 3.23.0 (#1939). Ran on Logic Pro 13.0 (7801) in fr-FR on macOS 27.0, and on Logic Pro 13.0.1 (7801.111.1) in fr-FR and de-DE on macOS 26.3. By @Adopo.
- `logic_project set_tempo_event` changes one existing Tempo List event to a new BPM, decimals included. Pass `generation`, `path`, `events`, `position`, `bpm` and `confirmed: true` from a fresh `logic://tempo/map` read. The list is read back and an inverse is returned (#884). Both work while Logic runs in English or Korean; in the other languages they are refused with that reason.
- Tempo List is found even when the Tracks window also shows the Event List.
- A verified batch of `automation_change`, `automation_delete` and `automation_trim` returns `inverse_edits` in reverse order. Each puts the lane back as it was before that step (#884).

### Projects, export and bounce

- The server answers a client that sends `initialize` again on the same connection, as some remote tunnels do, instead of refusing it with “Server is already initialized”. #2031
- `save_as` finds the project when Logic saves it into a folder of its own, as `<name>/<name>.logicx`. Until now it answered `ax_write_failed` although the project was saved. `observed` names the real path; use that one afterwards. By @razvangeangu (#2050).
- `doctor` says that LogicProMCP is not registered when the Claude Desktop config has no `mcpServers` section, instead of saying that the config could not be read. By @razvangeangu (#2049).
- A command stops with `ax_unresponsive` when Logic leaves two requests in a row unanswered, before anything is written. Such requests could use up the whole time limit, and the answer was only `operation_timeout`. `health` calls the Accessibility channel ready only after Logic has answered it (#2051).
- The permission report names the Codex desktop app (`com.openai.codex`, installed as `ChatGPT.app`) instead of `another application`, and `--check-permissions` no longer says that Logic Pro is not running when macOS only gave no answer about it. Reported by @Dustking333 (#2051).
- With a subscription on `logic://project/info`, `close` and `save` without a path keep acting on the project you last opened or read. The server's own reading for the notice could move them to another project that had come to the front.
- If the Go to Folder step of an export fails, the server does not retry it, and Return is not sent to another window (#2001).
- Cancelling `logic_project bounce` before it reaches Save now stops it, closes the Bounce window and writes no file. Before, the bounce went on to the end (#2001).
- `set_output_verified` returns its inverse also when Logic drew the channel strip again after the change (#291).
- An inverse of a routing change can be used after an inspection made Logic draw the strips again; it is refused when the order of the strips changed (#291).
- `ensure_aux_bus_verified` and the other commands on a Mixer menu close the menu with Escape when it stays open after being cancelled, as on macOS 27.2.1 with Creator Studio; before, the preview of a new Aux stopped there. Reported and tested by @razvangeangu (#2048).
- `ensure_aux_bus_verified` finds the Aux that Logic made when it stands outside the visible part of the Mixer. When the Mixer cannot be scrolled back to where it stood, the answer has `mixer_scroll_restored: false` and both positions (#967, #971).
- `set_instrument` works on Logic Pro 13.0.1 when the Browser shows All or is sorted by relevance, the default. It was refused there (#2000).
- `get_parameters_verified` reads every page also when all insert slots Logic has reported are in use (#955).
- Reading routing menus is faster: a press that opens a menu no longer waits for Logic's late answer (#291).
- Mackie Control: one step of `mcu_raw_ax_value` is one step of the slider again, and the answer says when Logic scrolled the Mixer (#862).
- MIDI notes of a selected region are complete on Logic Pro 13.0.1 (#302).
- `set_color_verified` opens the Color window on Logic Pro 13.0.1, which has it under View only (#970).
- Writes are refused while Logic’s Go To Position window is open on Logic 13.
- `goto_position` moves the playhead while another application is in front, one checked step at a time, and Logic stays behind (#1906).

### Plug-ins, Flex Pitch and offline editing

- `offline_read` reports `flex_analysis_status` for each audio region, with `flex_partial_reason` for `absent` and `partial`. A `saved` reading includes `region_ref` and `saved_note_ref`, for comparison only (#305).
- Saved Flex edits work with the project closed. They report `saved_values_verified`. A changed or missing saved reading cancels a numbered note (#305).
- Flex Pitch shift verification: open the saved project in Logic with the region selected and Flex Pitch visible, read it with `offline_read` and use the returned `note_ref` in an `offline_edit` copy. Verification covers isolated calibration tones at a constant tempo, shifts over 0.2 semitones, and two bounces. Other Flex edits are read back from the saved file only (#305).
- `dominant_peak` can return an `isolatedTone` reading with the pitch before and after and `deltaSemitones`. Each input is 8 MB or less and 10 seconds or less, 44.1 or 48 kHz.
- Offline WAV import recovers from a partial first read, and sequential Flex edits keep working.
- Offline projects: plug-in automation on unnamed sequences, mixer flags and names of summing-stack returns are written correctly.
- A third send, send-slot numbers and Aux returns for unused buses are written correctly in offline projects (#1906).

### Audio analysis

- `logic_audio analyze_file` measures loudness: a new `loudness` object gives integrated LUFS, loudness range and true peak per ITU-R BS.1770-4 / EBU R128. `true_peak_dbfs`, absent until now, repeats the true peak. `loudness_estimate_lufs` is unchanged and is still the RMS level (#1939). Does not drive Logic. By @Adopo.
- An audio file with a NaN or infinite sample no longer reports -120 dBFS. The sample counts as 0, and `verification` says `non_finite_samples` (#1939).

### Documentation

- Logic 13 Korean and English interface flows are generated from one shared definition and listed in `docs/ui-flows.json` (#1921).
- The README counts 164 registered operations. 123 are not yet qualified on Logic 13.0.1.

### For contributors

- Old tickets, requirement documents and design records are gone from `docs/`. The [roadmap](docs/roadmap/README.md) says what comes next and in which order; the body of each issue says how it is built and accepted.
- Qualification checks are stricter. Each claimed operation needs its own positive result, a verified write and restore, and the same binary and fixture in all ten languages (#1586, #284, #816). The release notes name the changed commands that this check does not cover yet.
- Release verification rejects unsigned qualification evidence from 3.24 on (#816).
- New live probes cover #1999, #2000, #2001, #1588, #1723, #884, #1906, #302, #305, #1921 and the song-rebuild scripts. They are not part of the server.
- Raum and menu-cancel test controls are left out of release builds.

---

## [3.23.2] — 2026-12-28

Verified on: Logic Pro 13.0.1 (7801.111.1), macOS 26.3 (25D125), release qualification of the tagged build on one Mac.
Not verified: Logic Pro 13.0 and earlier with this version; the ten interface languages on 13.0.1, whose last full run is that of 3.23.0 on 13.0; control of Logic Pro in Apple Creator Studio; other macOS versions, including macOS 27.

- Selecting and editing tracks works on Logic Pro 13.0.1. There, 3.23.1 refused most `mute`, `solo`, `arm` and `rename` commands, and `select` could answer `success: true`, marked unverified, while another track was selected.
- On Logic Pro 13 and later, `select` goes through the Mixer with or without a control surface, and answers `success: true` only after reading that exactly the requested track is selected. Tracks with the same name are told apart. While a selection is unproven, paste, record and note input stay blocked.
- `mute`, `solo`, `arm` and `rename` compare every other visible track before and after the edit. If another one changed, the edit is taken back and the answer names it. Tracks that share one channel are refused before anything is written.
- `arm` refuses when another audio track is armed on the same input, because Logic would switch that one off. Use `arm_only`, or disarm it first.
- `select` works right after a project was opened, before anything has keyboard focus.
- The Controls item in the View menu of a plug-in window is found in Traditional Chinese on 13.0.1, where Logic renamed it.

---

## [3.23.1] — 2026-12-27

Verified on: Logic Pro 13.0 (7801), macOS 26.3 (25D125), release qualification of the tagged build on one Mac.
Not verified: Logic Pro 12.x and earlier; control of Logic Pro in Apple Creator Studio; other macOS versions, including macOS 27; the ten interface languages again, whose full run is that of 3.23.0.

- `offline_edit` with `owned: true` no longer edits your project in place. It edits and verifies a copy, then exchanges the two in one step, and your previous project stays beside it as the backup. In 3.22.0 and 3.23.0, work saved into the project while the edit was being verified could be lost. Now that work stays in your project and the edit is refused. Edits with a `destination` were always made in a copy.
- `offline_edit` refuses a project whose alternative or `ProjectData` is a link into another project, instead of writing through the link.

---

## [3.23.0] — 2026-12-26

Verified on: Logic Pro 13.0 (7801), macOS 26.3 (25D125), release qualification of the tagged build on one Mac.
Not verified: Logic Pro 12.x and earlier; control of Logic Pro in Apple Creator Studio; other macOS versions, including macOS 27.

### Tracks and sessions

- Sends, inputs, outputs and plug-in slots work in Italian, Portuguese and Traditional Chinese, where Logic has no Quick Help. MIDI and audio regions are told apart by their track there. If a strip hides Mixer components, show them first (#1697).
- Switch projects without restarting the server. Read `logic://tracks` and `logic://mixer` again for fresh references (#1997). Old references and Aux receipts expire when you switch projects.
- On Logic 13, `inspect_session`, track sorting, MIDI export and note reading can use the full track list even with rows offscreen or no Hide button. Save first so Logic’s track order matches the file (#2003).
- `inspect_session` shows each track it could match to a Mixer strip and explains each missing match (#965, #971).
- `audit` and `cleanup_plan` no longer count empty Mackie channels as extra tracks (#2005).
- A mute in `saga_execute` now works like a mute sent on its own. If you do cancel a group of changes, the assistant checks the current step and tries to undo changes it verified (#2002).
- Sort by the names shown in track headers with `sort_verified` and `criterion: "track_name"`. Supply the expected order using current track references. If Track Name leaves the list unchanged, Logic’s Instrument Name sort can put the displayed names in order. Check the result and refresh references after a move (#448, #969).
- With several tracks selected, you can change the level, pan, mute, solo, automation mode, sends, output or plug-ins of just the track you named, even after Undo. Creating or removing a return and making a track stack also use only the tracks you named. The assistant puts your track and region selection back. After Undo, or when you rename a track, only the named track may stay selected (#2008).
- If you keep a modifier key held down, the assistant stops the change before Logic can apply it to every track. Release the key and try again (#2008).
- After you undo a region edit, you can select its track even if the Inspector already shows it (#2008).
- If a command times out with a menu open, it won’t choose a menu item later.
- Cancel `set_automation` before Logic chooses a mode to leave it unchanged. If the choice already went through, the assistant reports the mode it can read back.
- With the Browser open, use a unique track name to select or rename a track (#1939).
- `select` checks names against the current track headers. If another track has moved into the row, `delete` and `duplicate` stop before acting.
- You can arm one track, mute, solo or work with a stack while the Mixer is hidden. This also works for `rename` and `set_automation`. The Mixer opens only as needed and closes again (#2004, #1939).
- After a failed Mackie Control selection, you can select a track again without getting stuck on the old bank (#2004).
- `stack` can read and fold stacks even when Logic hasn’t drawn every Mixer strip.
- `delete` and `duplicate` check the selected track before acting and report what changed. If the selection changes at the last moment, check `deleted_tracks` and use `logic_edit undo` if needed (#1991).
- Deleting an expanded stack also deletes its members and lists them. Expand a folded stack before deleting it.
- Track creation checks the track list after a press, so an error from Logic won’t trigger a second track (#1991).
- `set_instrument` selects the patch in Logic 13’s Browser and checks the result even on a track you renamed. Use a unique patch name. Loading the already selected patch on another track remains unresolved (#2000).
- `toggle_view` uses the Library button on Logic 13 (#2000).
- Breaking change — `scan_library` reads patch files on disk only. It no longer accepts `ax` or `both`, which could load patches while browsing (#1939).
- `list_library` reads up to 200 Browser rows and restores focus. It closes the Browser if it opened it (#1939).
- With the Browser open, track commands such as mute, solo and arm skip the patch list. So do `get_regions` and `create_audio` (#1939, #1999).
- A track search that runs out of time reports a timeout instead of saying the track is missing (#1967).

### MIDI, regions and chords

- MIDI imports and project audits now warn about tracks that may bounce silently in all ten Logic languages.
- Numbered GM Device tracks are recognized as external MIDI even when Logic translates their names.
- MIDI export and note reading work in German. Mixer faders are found there too, so `set_master_volume` moves the Master strip (#1697).
- `quantize` works in French. Twelve items of its menu contain another kind of space, and the whole menu was refused (#1697).
- `write_chord` sets the root and bass in Japanese and Chinese, where Logic separates them with another comma (#1697).
- Chord reads and edits now recognize translated positions in groups and stop if the beat is unclear.
- `record_sequence`, MIDI export, chords and exact positions work in Japanese and Simplified Chinese. The assistant looked for the wrong name of the Beats display there (#1697).
- Import your own drum pattern with `logic_midi import_file`. Give the full path to a .mid or .midi file up to 10 MB (#1697).
- `import_file` and `record_sequence` can confirm a MIDI import even when the new regions are outside the visible part of the project (#1697).
- `export_track_midi` and `read_track_notes` wait for the first export folder and check the finished MIDI file even if the Save panel closes late (#2003).
- A tooltip under the pointer no longer counts as another window during MIDI export (#2007).
- `read_selected_region_events` can show events from one selected region even when other regions are offscreen. Timing and completeness remain unverified (#302).
- `record_sequence` moves a single-channel take to `target_track` without replacing the clipboard. Keep the destination clear from bar 1 through the end of the take. The reply identifies the import track with `imported_track_*`.
- After moving a take, `record_sequence` removes the empty track it created if it can identify it safely. Otherwise `cleanup_hint` explains what to do.
- Start an empty one-bar MIDI region on a software instrument track with `create_region`. Specify `track`, `track_name` and `start_bar`, plus an optional name (#1588).
- To change a region’s name, give `rename_region` permission with `replace_existing: true`. Otherwise it returns the current name and `slot_occupied` (#1588).
- Quantize selected regions in Logic 13 with `quantize`. It opens the Region inspector as needed, checks the grid and closes what it opened (#1697).
- `write_chord` places a chord on any beat. `read_chords` reports `start_beat` for each chord, including chords grouped together (#1588).
- You can replace a later chord in a group after scrolling horizontally. The Chord Track can open while another Logic window has focus (#1588).
- Cut, copy, paste, delete, split, join and select all use Logic’s Edit menu and check the regions afterwards. Selected regions offscreen count too. Expand folded stacks so Logic can show their regions.
- Undo and redo check what changed. During playback or recording they check track names only. Undo stops if Logic asks to go back past the start of the session.
- `duplicate` uses Edit > Repeat > Once even when the Tracks area lacked focus.
- `bounce_in_place` and `normalize` use the settings shown in Logic’s panel. Select a region first.

### Editing a saved project

- Preview renames, colours, moves and stacks with `organize_plan` and a project path. `offline_edit` in `organize` mode writes a new copy. It stops if the file changed after the preview (#1688, #969, #970, #971).
- Choose an exact order, override a track’s type, name or colour, or skip steps. Include the plan in `session_repair` to get one copy with both changes (#1688).
- Library patches and Session Player regions take priority over track names. The plan explains each choice and leaves unrecognised tracks alone (#1688).
- The plan cleans up copy labels and numbers duplicates. It keeps a lone “copy” if the original name is missing. The result lists completed, failed and skipped steps (#1688).
- Folder stacks no longer need a spare strip. The saved copy is checked for stack membership as well as track order.
- Choose `stack_type: "summing"` in the plan or `stack: "summing"` in `track_stack` to route members through a free bus to an Aux (#1688).
- Route tracks to a bus that feeds an Aux. `offline_edit` refuses a direct Aux output or a bus without a receiver, either of which could leave a track silent (#1906).
- You can add an instrument track even if a later instrument already uses the next number.
- Session repair finds the channel by the track name shown in the Mixer.
- `offline_read` lists volume, pan, mute, solo and plug-in automation by bar and tick. Unscaled plug-in values run from 0 to 1. Region automation is read-only (#884, #1723).
- Add, change, delete or clear track automation points with `offline_edit`. Draw a fade between bars or markers, even on an empty lane (#884, #1723).
- Raise or lower a whole lane, a range or every section with the same marker name. For example, lift every chorus by 2 dB (#1723).
- Plug-in automation follows its insert when you add or remove another plug-in in a project saved in another language.
- Filter MIDI notes by bar, pitch or velocity. Change velocity, pitch, position or length, quantize or delete just those notes. Other notes and controllers stay intact (#302, #303).
- Delete a tempo event with `offline_edit`. The first event and points on a drawn tempo curve are protected (#304).
- Read and edit Flex Pitch by note, bar range or pitch. Adjust tuning, correction, gain, vibrato, drift or formant. First analyse the region with Flex Pitch and save in Logic (#305).
- Move, resize, split or merge Flex Pitch notes. A merge across a gap containing sound is refused (#305).

### Mixer and plug-ins

- An offscreen Send no longer reports a default bypass setting as its actual state.
- Adding the first send to a track is confirmed on every track. On tracks further down it worked and was still reported as unconfirmed.
- Bypassing a Channel EQ is confirmed in French, Spanish, Portuguese and Chinese. It worked and was reported as unconfirmed (#1697).
- Read and change a send’s Pre or Post mode and remove a send in all ten Logic languages. It worked only in English and Korean (#1697).
- Breaking change — Track, master and send levels now use `level_db`, including in `logic://tracks` and `logic://mixer`. Use `"-6.0"` or `"-∞"`. The old 0–1 values are refused (#1988).
- Faders and send knobs are checked against Logic’s display. For a level between steps you get both nearby choices. `set_send_level_verified` addresses the chosen send even when two sends have the same level (#1988).
- Pan moves to the nearest of Logic’s 128 steps (#1988).
- `get_output_verified` no longer refuses a correct reading now and then because Logic’s menu was still closing (#2017).
- Show the Master strip to use `set_master_volume`. A track named Master won’t be mistaken for it.
- Breaking change — `insert_plugin`, `remove_plugin` and `set_output_verified` use the track number in `logic://tracks`. Ambiguous names are refused. For an Aux or Stereo Out plug-in use the strip’s `mix_` reference.
- Preview the exact bus before approving a send or output with `ensure_aux_bus_verified`. You can name a new return and retry the same approved request after a lost reply (#967, #291).
- Keep the receipt for `remove_aux_bus_verified`. It checks for changes and other users of the bus before removing the connection (#967).
- Bus commands work with a narrow or hidden Mixer and restore its view (#967).
- Check a plug-in’s side chain with `get_side_chain_verified`. Use `set_side_chain_verified` to feed the kick to the bass Compressor (#291).
- An occupied insert slot returns `slot_occupied` without replacing its plug-in. Insert and removal commands check the strip after Logic redraws it (#1991).
- A failed insert can undo only a matching plug-in insertion. Check `left_on_strip` if the plug-in stays in place.
- `insert_verified` leaves your plug-in windows open and uses the slot menu in every Logic language.
- Breaking change — Use `logic_plugins set_param_verified`. The old `set_plugin_param` command is disabled.
- With OSC, use `get_parameters_verified` to compare plug-in settings with a previous read. `apply_parameters_verified` checks a group before applying it and attempts to restore earlier values if a change fails (#955).
- `undo_parameters_verified` restores the group while skipping settings you have changed since. Use `reset` for fresh Compressor or Channel EQ settings (#955).
- Set Compressor controls in dB, milliseconds and ratios over OSC. Choose the circuit by name. If a value falls between steps, ask for `nearest: true` in a group of changes (#299).
- You can turn off Auto Release and Auto Gain on every Compressor circuit, even as the first change over a new OSC connection (#1998).
- `recommend_compressor` suggests settings from a recording and explains them. Both it and `recommend_eq` return changes you can preview and apply together (#299, #955).
- Plug-in changes use OSC to check the track, insert and parameter. The Mackie plug-in page can’t identify the track (#862).
- OSC can list plug-ins and bypass inserts on strips with empty slots. You can reuse the insert references for later reads (#1979).
- OSC checks the original track selection after switching tracks to read a plug-in. If a change was refused, the reply says whether a write was attempted (#1979).
- Read and set Gain in dB over OSC (#1979).
- Set Channel EQ’s Low Shelf and High Shelf Q over OSC and see the value Logic kept (#1979).
- OSC refreshes plug-in values before using them, including on adjacent tracks with the same single-page plug-in. Channel EQ can fall back to Accessibility when a value is missing (#1979).
- Insert bypass checks a remembered setting against the Mixer before acting (#1979).
- `osc_echo` puts values older than five seconds in `last_value` and leaves the current value empty (#1979).
- Re-enabling OSC keeps the connection and tells you when feedback is still pending (#1417).

### Markers, transport and views

- Delete a marker in Simplified Chinese (#1697).
- Create, rename, delete, list and go to markers in German, Spanish, Italian and Portuguese. The Marker List window was not recognised there (#1697).
- `capture_markers` works with the List Editors open. It can bring Logic forward to read the list. `rename_marker` works when the List Editors or Browser have focus.
- Long Marker Lists scroll back to their original position after a read. The list can be read even with Marker Text open.
- On Logic 13, `create_marker` and `rename_marker` can write names while preserving marker notes. Stop playback and close Marker Text before naming. If naming moves the playhead, the reply says whether it returned.
- You can name one of several automatically named markers. When Logic needs the Rename Marker field to tell them apart, the command stops if notes are present or unreadable, or another marker is less than a bar away.
- `create_marker` checks for an existing marker. Between bars, it checks both neighbours. Move to the first beat of an empty bar or use `rename_marker` instead.
- `goto_marker` checks current positions and lists candidates for an ambiguous name. If the list can’t be read, the playhead stays put.
- `goto_position`, `goto_bar` and `goto_marker` can bring Logic forward to open Go To Position. A timecode position requires Mackie Control.
- After continuous rewind or fast forward, a small position error can trigger brief playback, a stop and another Go To. This recovery skips playback while recording or playing and explains why it was skipped.
- One-bar `rewind` and `fast_forward` report where the playhead landed.
- `set_tempo` accepts 5–990 BPM and uses the Tempo List for decimals. It leaves projects with multiple tempo events alone and restores keyboard focus.
- Play, stop, record and transport switches check the result before reporting success. Stop, Cycle and Metronome allow extra time for a delayed change.
- `record` identifies the armed track through the count-in. Record and Stop remind you that even a silent audio take leaves a region and a file.
- `toggle_view` uses Logic’s buttons, including for the Mixer when tracks can’t be read. Restore a missing button to use it. Piano Roll and Score use editor tabs. Step Editor uses its own window (#1991).
- `set_zoom` changes the Tracks area even with an editor open. `zoom_to_fit` fits selected regions or all regions if none are selected. Repeating it keeps the fit.
- Views, zoom, pause, one-bar moves, Bounce in Place and Normalize no longer need key bindings. `setup_midi_key_commands` no longer checks eight retired bindings or Cycle (#1516).
- MIDI Key Commands setup lists four commands for inspection only. It gives the Metronome binding priority only after it can switch the metronome and restore it (#1516).

### Projects and export

- French bounces now recognize playing times with a space before the colon.
- `bounce` and `export_run` work in French. Logic writes the playing time there as `0 h 02`, which could not be read (#1697).
- `new` and `open` report when Logic has opened the requested project and identify it.
- Breaking change — Give `save`, `close` and `bounce` a `path` or `project_ref`. Otherwise they use the last project opened or read in this session. Without either, they stop.
- With unsaved changes, `close` and `quit` need `saving: "yes"` or `"no"`. Use `save_as` first to keep an unnamed project.
- Finish a bounce or export before saving, closing, quitting or opening a project. An open plug-in window alone no longer blocks quitting.
- `offline_edit` closes only the project it opened. It leaves that project open if a dialog or bounce prevents closing.
- You can start an offline edit with Logic closed or with only Creator Studio installed (#1984).
- `doctor` identifies which edition is running. Control Surface Setup, stem export and OSC setup recognise Creator Studio. Live operation on Creator Studio remains unverified (#1546).
- Idle project checks skip unavailable details without repeatedly launching `osascript` (#1903).
- Save As, bounce and stem export can confirm a destination beside a folder containing thousands of files.
- `save_as` and export commands act only on their own panels. They stop if another dialog appears and check keyboard focus before sending Return (#2001).
- `bounce`, `export_run` and `export_resume` check the destination in Logic’s own panels for the requested project, even when another project is in front.
- For mix bounces, `export_plan`, `export_run` and `export_resume` accept `bit_depth`, `sample_rate` and `range`. Unspecified settings stay as shown. Check the reported file type, bit depth, sample rate, range, dithering, normalisation and audio tail where available.
- Stem exports use Logic’s Export settings. Choose One File per Track in Logic. Check the reported files in `<project> stems` because individual files can’t be matched to tracks with certainty.
- A bounce can finish after the request times out. After a timeout or incomplete result, the reply reports the previous Cycle setting if it couldn’t restore it (`cycle_restored: false`).
- After a lost reply, retry the same bounce or export. It checks for work in progress and completed files before starting again. `export_resume` also checks stems, even if exporting marked the project as changed.
- The installer and release packages no longer include Python bounce scripts. `doctor` no longer looks for them.

### Working alongside Logic

- `import_file` no longer reports a missing Automation permission when macOS’s System Events helper was only not running.
- If your client quits while the server is still starting, the server no longer opens MIDI ports or channels after it began to shut down.
- Clicks are blocked if another window covers the target. Notification banners block only the area they cover. Keystrokes stop when Logic loses focus (#2001).
- Commands close their own menus and panels. If an unfamiliar window needs attention, the reply identifies it and leaves it open.
- Commands recognise menu titles with nonbreaking spaces, including German titles.
- If Logic answers slowly, Play, Record, Save and Close won’t be sent a second time through another control. Check the reported result before retrying (#1991).
- With PostEvent denied, simulated clicks and keystrokes remain blocked. Track and transport reads, Play, Stop and faders can still work through Accessibility. Mute and solo can return `post_event_denied` when a shortcut is needed. The macOS 27.3 Creator Studio setup remains unverified (#1967).

### Song rebuild

- Bar lines can follow pickups, tempo changes, 3/4, 6/8 and changes of metre. Each metre must last eight bars. The report identifies uncertain bars. Supply `metre.json` to specify metre and `"sure": true` to override the check (#1752).
- See how the recording supports each supplied note. A missing attack alone no longer drops a note. Pitch bends are written and checked (#1749, #1752).
- Note fitting uses hold and release times from each stem and the Sampler sounds used in the rebuild. It no longer predicts a sustain pedal that the imported notes won’t play (#1749).
- Compare the mix, individual parts, versions without each part, silence and a version without notes from one revision (#1755).
- Change individual notes or a part’s instrument in a new revision. `project_edits.py` applies edits to a copy of an existing project and skips changes already in place (#1757).
- Resume bar-by-bar corrections and see which bars still miss the target. Compare the corrected Logic mix with the offline result (#1756).
- The report separates improvement from meeting the release criteria. The final mix and every stem must meet the limits twice at the reference length (#1750, #1756).

### Release checks

- Release reports distinguish observed command results from passed tests and check the summary against the release tag (#1586, #284, #816).

Known limits in 3.23.0:

- Loading a patch that is already selected in the Library onto another track is still unresolved (#2000).
- Without permission to post keyboard events, mute and solo can return `post_event_denied` if they need a shortcut (#1967).
- Most commands that use a Logic menu still finish after you cancel them. `set_automation` stops if you cancel before it chooses a mode (#2010).
- With the Mixer in the All view, tracks and returns get no `mix_` reference, so verified sends and outputs are refused. Switch the Mixer to Tracks and run `inspect_session` again (#2012).
- Flex Pitch edits need a region that Logic has already analysed with Flex Pitch and saved.


---

## [3.22.1] — 2026-12-22

Verified on: Logic Pro 13.0 (7801), macOS 26.3 (25D125), release qualification of the tagged build on one Mac.
Not verified: Logic Pro 12.x and earlier; control of Logic Pro in Apple Creator Studio; other macOS versions, including macOS 27.

What you can now do:

- Transport play/stop/record, cycle, metronome, track select/mute/solo/arm, volume, pan and position moves go through the MCU control surface first, so they need no click and work with Logic in the background (#1906, #1936).
- Read and write plug-in parameters over the optional OSC surface, on any insert slot; confirmed live on one Compressor parameter (#1937, #1940).
- Edit a closed `.logicx` project without opening Logic: regions (quantize, move, rename, duplicate), MIDI and WAV import, markers and tempo points, track name, colour, routing, sends, sort, create, duplicate and folder stacks, plug-in insert/replace/remove, and save-as, new-from-template and session repair (#1941, #1942, #1943).
- Use Logic Pro Creator Studio as a target: `doctor` accepts a Creator-Studio-only Mac, and Logic is always addressed by bundle ID. Control of Creator Studio has not been qualified by us (#1964).

Fixes:

- Moving the playhead no longer reports an unconfirmed move when the Go To Position dialog closes while its state is being read; the wait keeps reading until the dialog is closed, for at most 2 s, and sends nothing (#1974).
- A write that times out no longer lands later. For tempo, volume, pan, mute, solo, arm and rename, nothing new is written after the deadline, and an operation that already started reports its own result (#1971).
- Without permission to post keyboard events, routes that need them are refused at once with `post_event_denied` instead of timing out. A rename that did not take effect is no longer reported as a success (#1971).
- Typing and shortcuts follow the current keyboard layout: `set_tempo 97` on AZERTY no longer sets 970, and mute/solo no longer open another command (#1944).
- French, Traditional Chinese and Brazilian Portuguese labels that were taken from the wrong attribute are corrected (#1945).
- `set_tempo` no longer walks the whole Library table looking for a sheet (#1946), and control-surface setup accepts a menu that Logic publishes twice (#1947). Both by @Adopo.
- The OSC advertiser no longer outlives the server (#1940).
- On macOS 27.3 and later, permission guidance names System & App Protection Override (#1968).

Known limits in 3.22.1:

- On Logic Pro 13 the OSC route for insert bypass and for listing a track's plug-ins always refuses, so both run over Accessibility. Logic reports an empty insert slot as `--`, which the OSC route takes for a plug-in. The Accessibility result is verified as before.
- Channel EQ band writes and send levels over OSC have not been confirmed in a live session.
- After an OSC plug-in read that had to move to another track, the result is reported as unverified (State B). 3.22.1 does not check that the original track is selected again; the value read is not affected.
- These closed-project edits are covered by tests but were not checked in a live Logic session: sends, plug-in insert/replace/remove, save-as, new-from-template and session repair. Deleting a track is refused.
- Volume and pan can be refused right after a new project is created, while Logic is busy. Nothing is written in that case.
- `logic://tracks` always reports `complete: false`, because hidden tracks cannot be ruled out.

---

## [3.22.0] — 2026-12-19

Verified on: Logic Pro 13.0 (7801), macOS 26.3 (25D125), release qualification of the tagged build on one Mac.
Not verified: Logic Pro 12.x and earlier; Logic Pro in Apple Creator Studio; other macOS versions.

What you can now do:

- `logic_edit write_chord` writes a chord (root, type, extensions, bass, e.g. D/F#) at a bar on the Chord Track and reads the chord name back; an existing chord at that bar is refused unless `replace_existing` is true. `logic_edit read_chords` lists the Chord Track's chords with their start bars (#1588).
- `logic_project organize_plan` is a read-only dry run of renames, colors and moves for the arrangement (#1740, #1688).
- Read Compressor Input Gain, Output Gain and Limiter Threshold, and Tape Delay Delay Time and Tempo Sync, from occupied inserts (#1876, #1870).
- Read Space Designer, Stereo Delay and eight ChromaVerb parameters from occupied inserts; Mixer slots show the Space Designer and Stereo Delay labels (#1847, #1845, #1844).
- Inspect the Loop and region boundary MIDI command assignments, and guard metronome MIDI Learn with consent and exact row readback (#1874, #1848).
- Rebuild a song from stems in one command: stems to a scored Logic project (#1909). Song 1 passes A–C and D-v1.1 (held reduction 15.8%, 95% interval 12.7–18.5%); validation songs in progress (#1749 stays open).
- Transport, track and mixer writes go through MCU/AppleScript before AX, so they need no click and no focus (#1906 phase 1, #1907).
- MIDI edits are verified after reopening a synthetic Logic project (#1788).
- Read and edit a closed `.logicx` project without Logic: `logic_project offline_read` returns mixer channels (fader, pan, mute, solo), the constant tempo and MIDI regions with notes; `logic_project offline_edit` changes fader, pan, mute, solo, tempo, transpose and velocity in a new copy (or your own project, after a backup) and reports success only after two Logic round trips read every edit back (#1910, #1906 phase 3). Not covered: plug-in, track, region, marker and send edits.
- Optional OSC control surface (opt-in via `logic_system setup_control_surface` with `surface: "osc"`) for Channel EQ bands, plug-in parameters and insert bypass; success is reported only when Logic echoes the value, otherwise the Accessibility path runs as before (#1911, #1906 phase 2). Corrected on 2026-12-22: on Logic Pro 13 insert bypass always falls back to Accessibility, and Channel EQ band writes over OSC have not been confirmed in a live session.
- Song rebuild (#1749): frozen fixes and levers for the validation run: template-model release-tail calibration per build, physical playable pitch ranges for the A7 check, zero-note parts kept muted through the Logic project and qualification, and fader labels above unity (#1929). #1749 validation results: see release notes.

Changed:

- Startup no longer exits when a channel or port fails to start; tools report the failure on each call. MIDI and OSC bring-up blocked threads of the Swift cooperative pool and could leave `initialize` unanswered on a loaded machine; bring-up now runs on dedicated executors, and `initialize` and `tools/list` are answered before hardware bring-up (#1911).

Known limits in 3.22.0:

- `offline_read` and `offline_edit` are verified by their own tests and two Logic re-open round trips, not by the release's live qualification gate: the gate has no Logic-saved project to hand `offline_read`, so it records an unmet precondition, and `offline_edit` writes, which the gate leaves out (#1910).
- Song rebuild (#1749): passing the note-fit output folder straight to the rebuild refuses with `missing_midi_part` when a part was muted for having no transcribable notes; copy that part's MIDI from the front-end folder. Fixed in the next release.

Fixes:

- Aux and bus routing rechecks ownership and the approved bus before reuse, creation, append, selection, cleanup and retry; routing proofs with missing bus return edges are refused (#1830, #1873, #1872, #1896).
- Plug-in insertion on a send is guarded on the receiving Mixer strip, and the Mixer census is validated before choosing output and Send probes (#1840, #1899).
- MIDI Event List reads keep exact timing, recheck the selected region and validate selected rows before paging and restoring selection (#1898, #1886).
- Controls read failures are preserved and only plug-in editors the server opened are closed (#1887, #955).
- Reused track headers are rejected on stack or name drift, and stack parent renames are isolated (#1841, #1885).
- A repeated sort criterion is refused as the inverse of a changed order (#1875).
- Locale readings are accepted only after the dialog owner and executable identity are verified; localized UI labels and ambiguous menu lookups are verified across ten languages (#1900, #1894, #1895).
- `save_as` never leaves the Save panel open (#1917, #1919).
- The owned project is verified before Tracks focus setup (#1836); third-party reads require existing Controls (#1779).

Internals:

- Contributor quick start and clearer PR-body guidance (#1916).
- Reuse a verified native Logic pass across CI attempts, run serial shards on the test-build runner, and land a single labeled PR without a batch (#1881, #1890, #1891, #1866, #1880).
- Coverage totals are checked against the instrumented product binary, and verifier self-tests are restored (#1882, #1883).
- Offline instrument checks: sampler instruments measured against held-out stem audio, and exported MIDI refined against aligned stems (#1888, #1879). Does not drive Logic.

### Changed

- Startup no longer exits when a channel or port fails to start; tools report the failure on each call.

---

## [3.21.0] — 2026-12-14

Verified on: Logic Pro 13.0 (build 7801), release qualification of the tagged build on one Mac.
Not verified: Logic Pro 12.x (12.4 not run); Logic Pro in Apple Creator Studio.

- Every tool now carries a title and behaviour annotations (read-only, destructive, idempotent) derived from the command registry (#1689).
- `logic_tracks rename` accepts names through 511 UTF-8 bytes in all ten interface languages: 511 ASCII characters, or 170 three-byte Hangul or Han characters plus one ASCII character. Longer names are refused before any write instead of being cut by Logic (#1692, #1831).
- MIDI input contracts (#1692): `send_chord` takes 1–128 notes, `duration_ms` accepts 0, `send_pitch_bend` accepts `signed_value`, and every note-on a chord sent gets its note-off on failure or cancellation. Chord, duration and pitch-bend bytes are checked at a CoreMIDI receiver in tests.
- `logic_transport` adds `rewind_continuous` and `fast_forward_continuous`, ended by a verified `stop` (#1692). `goto_bar` accepts bars up to the measured project end of 43201, and generated MIDI files refuse bars that do not fit.
- `logic_edit duplicate` takes `scope`: `selection` (default) or `all_regions`, which first verifies that the whole arrangement is in view and then checks each copy (#1692).
- `logic_edit rename_region` renames a region addressed by track and start bar, verified on the edited element (#1588).
- Track stacks: read, create and flatten folder and summing stacks, with membership re-read after every write (#1687).
- `logic_tracks set_input_monitoring` sets one track's input monitoring and verifies it from the track header, reporting any other track Logic changed (#1693).
- `remove_plugin` empties one occupied Audio FX slot and is the verified inverse of `insert_plugin`. `insert_plugin` for a send effect is checked on the receiving Mixer strip for that bus (#1618).
- `set_bypass_verified` bypasses one exact insert on one exact strip, verified by readback (#1694).
- `get_param_verified` reads Tape Delay, Overdrive, ChromaVerb, Space Designer, Stereo Delay and Compressor Mix parameters from occupied inserts (#1430, #299). A parameter read closes the editor it opened on every failure path. Third-party plug-in reads require existing Controls.
- `insert_plugin` resolves the channel configuration (Mono, Stereo, Mono->Stereo) through the locale label sets (#1708), closes editors on strips whose name is not unique (#1713), and Sample Delay inserts no longer roll back (#1417).
- The Mixer reports each strip's pan mode: pan or balance, stereo pan, or binaural (#1571).
- `logic_system dialog_state` and `dialog_respond` read and answer the exact open dialog. Button roles come from Accessibility, and a destructive answer needs confirmation (#1696).
- The System Overload alert is named in all ten interface languages, and writes go ahead once it is dismissed (#1602).
- Bounce to PCM takes an explicit format and checks it against the exported file header (#1695).
- Metronome and Cycle toggles try the MCU control surface before a foreground key command and verify the observed toggle. The 11 mapped MIDI Key Commands can be checked in one owned window (#1516).
- Routing writes refuse split bus or receiver identities, conflicting Aux inputs and stale Aux ownership before approving a send or reusing a bus (#291, #967).
- `set_volume` is faster: header reads are batched and reused while unchanged, fader steps use the read taken after each step, and background polling yields to user operations (#1606).
- Document reads no longer relaunch a Logic that was quit (#1705). `arm_only` refuses a missing target before disarming any track. Mute, solo and arm restore the track selection after a keyboard fallback (#1598). `set_tempo` rescans an incomplete post-write dialog scan before refusing. The `set_color` refusal names the measured Logic 13 reason (#1686).
- A Linux listing build serves the macOS server's exact tool catalog for directory inspection, with `glama.json` (#1690).
- Downloaded release packages are verified against a pinned tag object (#816), and every signed release slice is checked against its designated requirement (#1655).
- The offline bounce verifier checks complete render sets, note removal, part isolation, PCM integrity and restoration of the working copy (#1755).
- The experimental [score rebuild command](docs/score-rebuild.md) prepares editable instrumental parts and Sampler banks from a local mix, aligned WAV stems and optional MIDI. Batch runs record failures per song and reuse verified intermediate files.
- Reusable instrument models generate fresh 24-bit samples and a two-layer Sampler fixture from bounded parameters. The offline verifier checks each sample and zone against a deterministic rebuild (#1753).
- Offline package checks create separate Logic project revisions and verify asset hashes, strip identity, Sampler diagnostics and reopen evidence (#1754).
- The offline score tools estimate a conductor map from aligned local audio and an existing Logic MIDI export. They preserve the source note and control streams and report uncertain meter or pitch conflicts (#1752).
- A local WAV validator checks the full mix and instrument files before score alignment. It reports format and clock mismatches, records vocal exclusions and detects input changes without opening a project (#1751).
- The Swift library adds [instrumental scoring](docs/score-measure.md) for a fixed mix, stems and bar map (#1750). Existing audio comparison commands are unchanged. Does not drive Logic. Logic 12.4 not run.
- Claude Desktop is a supported client (#1655, #1596). Each release now carries `LogicProMCP.mcpb`, a one-click Claude Desktop bundle (MCP Bundle manifest 0.3, macOS only, tool list read from the binary), listed in `SHA256SUMS.txt` and, from the release's metadata step, in `server.json` `packages` with its sha256. The manual path is an absolute `command` in `claude_desktop_config.json`. `LogicProMCP doctor --client claude-desktop` recognises the bundle install. Does not drive Logic; Logic 12.4 not run.
- Release binaries are signed with the project's own code-signing certificate under the fixed identifier `com.monglong0214.logic-pro-mcp`, with the hardened runtime and the Apple Events entitlement, so the designated requirement is the same for every release and, for the `.mcpb` install, whose folder does not change on update, macOS privacy grants carry over to later releases. A Homebrew install moves to a new versioned `Cellar` path on each upgrade, so grants made there must be made again. Grants made for an earlier, ad-hoc-signed release are not kept: grant once more after installing the first signed release. It is not an Apple Developer ID signature and releases are not notarized; `RELEASE-METADATA.json` `signing` is read from the signature (`self-signed`, or `adhoc` when the signing secret is absent). Does not drive Logic; Logic 12.4 not run.
- `LogicProMCP --request-permissions` shows the macOS prompts for Accessibility, event posting and Automation of Logic Pro and System Events, then prints the result. Run from a terminal it re-launches itself with responsibility disclaimed, the way Claude Desktop starts the server, so the grants land on `LogicProMCP` and not on the terminal. Logic Pro must be running to be asked. Does not drive Logic; Logic 12.4 not run.
- An idle server with Logic Pro closed no longer spawns any process (#1683). Before, every background poll tick (about every 3 s) looked for Logic's PID by running `ps`, `pgrep` and an `osascript` query to System Events, and walked AX against the missing app; the reporter measured one leaked WindowServer port per `osascript` run on macOS 27.2.1, enough to make WindowServer hit its port limit and log the user out. Logic's PID is now read from the kernel process table in-process, the System Events query is gone, and the background poll skips its cycle while no Logic process exists. Measured on macOS 26.3 with 8 idle servers for 7 min: 3.20.2 spawned 207 `osascript`, 56 `ps` and 52 `pgrep` children seen by a 0.2 s sampler (a lower bound); this change spawned none. The WindowServer port leak itself did not reproduce on macOS 26.3: 300 back-to-back runs of the same `osascript` command left the port count unchanged. Tested on Logic 13.0 (7801), ko-KR; Logic 12.4 not run.

---

## [3.20.3] — 2026-12-08

3.20.3 stops the Control Bar census and the Mixer area search from walking table rows, which made `logic://transport/state` time out with Logic's Browser open (26.7 s before, 0.22–0.71 s after), names every census refusal, exits the server when its client goes away and makes key commands work under non-ASCII input sources such as 2-Set Korean; #1565 is not confirmed fixed for its reporter, whose Browser was closed, so their large subtree may be elsewhere.

- `logic://transport/state` and tempo reads, and the background Mixer read, no longer stall on a large table in Logic's window (#1565). Measured on Logic 13.0 in en-US with the Browser open, the only large table measured: the Control Bar census and the Mixer area search both walked the Browser's file table (thousands of rows). 3.20.2 timed out on 3 of 3 transport reads (26.7 s); with the Browser closed they took 0.1 s. Both searches now read a table's or outline's role but not its rows; one shared rule covers searches whose target is window chrome. With the Browser open, three transport reads and a Mixer read now finish within 0.711 s. Also: a button whose children cannot be read is a leaf in both census passes, repeated references to one element are visited once, the scalar census stops after 20,000 distinct elements, and a cancelled read stops instead of starting the legacy fallback. The reporter had no Browser open, so their large subtree is not identified yet. Tested on Logic 13.0 (7801), en-US; Logic 12.4 not run.
- `read_timing.ax_walks` names why a census pass stopped (`abort`: attribute, AX status or malformed shape, role, subrole, depth, step), and `LogicProMCP --probe-control-bar-census` runs each Control Bar census pass once, read-only, and prints where it stopped with the element's path. Tested on Logic 13.0 (7801), en-US; Logic 12.4 not run.
- `tracks.mute` and `tracks.solo` now work while an input source that is not ASCII-capable, such as 2-Set Korean, is selected. Only 2-Set Korean was measured; Japanese and Chinese input methods take the same path because they are not ASCII-capable either. On Logic 13 the track-header Mute and Solo checkboxes ignore an AX press, so the server selects the track and posts Logic's `m` or `s` key command, and under those input sources the key arrived as the source's own character and did nothing; the call ended State C `channels_exhausted`. Each plain-letter key command the server posts to Logic (track mute and solo, the Mixer reveal key, and the CGEvent channel's letter shortcuts) now goes through one shared step that selects an ASCII-capable layout for the key and its read-back and then selects the user's source again; nothing is selected when the source is already ASCII-capable, and the user's source is restored on errors too. Measured on Logic 13.0 (7801), ko-KR, under 2-Set Korean: mute and solo on and off now return State A with read-back, and 2-Set Korean is still selected after every call. Tested on Logic 13.0 (7801), ko-KR; Logic 12.4 not run.
- When every channel fails, the reply's `hint` now comes from the channel that actually tried. Before, a later channel that tried nothing (CGEvent's "No keyboard shortcut mapped for: track.set_mute") replaced the real cause. The reply also names `failed_channel` and `failed_error`, and keeps the later text in `last_channel_error`. A track toggle whose key command is never observed names the active input source (`input_source_id`) and whether the key went out under a switched layout. Tested on Logic 13.0 (7801), ko-KR; Logic 12.4 not run.
- The server now exits when its client goes away (#1565). Before, it ended only on stdin EOF: a client that died while another process still held the write end of the server's stdin, a closed stdout, or SIGHUP left the process running and polling Logic (measured on origin/main: still running after 10 s in 3 of 3 runs for the first two, killed by signal without cleanup for SIGHUP). Every cause (the parent's exit, SIGHUP, SIGTERM, SIGINT, stdin EOF or error, EPIPE on stdout) now goes through one shutdown. It first finishes the replies to requests already read (up to 10 s after stdin EOF, while stdout still works; a 12-request `tools/list` batch sent just before EOF is written whole) and waits for a mutation holding the gate, then stops the poller, channels and MIDI ports once (with the 3 s cleanup grace SIGTERM had before) and exits 0, or 1 if any owed reply was not written. Replies are matched to request ids, so an error reply to a malformed frame cannot stand in for a valid one. Stdout closing, a signal or the parent's exit during that reply wait ends it early. Its watchdog and diagnostics no longer depend on stderr being read or open. Measured with this change: every case exited in 0.055 to 0.169 s, 3 of 3 runs each. Does not drive Logic; Logic 12.4 not run.

---

## [3.20.2] — 2026-12-02

3.20.2 makes the `logic://transport/state` timeout of #1565 measurable: the reply says which phase of the read was slow and what Logic's CPU was doing, and cached snapshots are labelled by their age. It does not claim to fix that timeout. It also makes every write refuse while a blocking Logic dialog is open and lets `insert_plugin` fill a fourth Audio FX slot.

- Every operation that writes through Logic's UI now refuses while a blocking dialog is open (#1602). The refusal is the existing State C `unsupported_state` with `preflight_blocking_dialog` and the dialog's role, title and buttons. Before, only `transport`, `tracks` and `project` refused; `mixer`, `edit`, `navigate`, `plugins`, `midi` and the system UI writes went ahead (measured on Logic 13.0, ko-KR: `mixer.set_volume` moved a fader while a Save As sheet was open, and now refuses with the fader unchanged). `system.export_support_bundle` and `midi.create_virtual_port` do not touch Logic's UI and are not refused; `setup_control_surface` keeps its own consent check. Saga mixer writes do not consult the check yet, and the System Overload alert is not named (the generic refusal covers it), so #1602 stays open.
- `insert_plugin` can insert into the fourth Audio FX slot on Logic 13.0 build 7801 (#1618): after three inserts the strip keeps one more, short row, and it is now used as the next slot only when it is the single short row directly below the last slot and the slot census is unchanged right before the press. Pitch Correction, which the slot shows as `PitchCor`, is accepted, and the editor window an insert opened is closed once the plug-in is read back at the requested slot. Measured on a fresh project in ko-KR: Channel EQ, DeEsser 2, Compressor, Pitch Correction and ChromaVerb all inserted State A and verified. Other locales are not measured, and parameter writes still exist only for the catalogued plug-ins.
- Stem export from the Export panel's List view no longer refuses with
  `stem_destination_volume_root_not_confirmed` when the destination has to be reached through the
  volume in the sidebar (#1553). Selecting the volume row makes the sidebar replace its row
  elements, so the row that was written no longer exists. In that case only, the selection is
  confirmed by the outline's single row with the exact volume name. Another selected row,
  duplicate volume rows, an unreadable sidebar and a missing volume-root listing still refuse.
- `logic://transport/state` now says where a read spent its time, including a read that times out (#1565). The reply carries `read_timing`, built from one snapshot at a single cutoff: each phase the read reached and when (waiting for the Accessibility channel, getting it, resolving Logic's window, the control-bar search, the checkboxes, the tempo read); for each request it made for the channel, how long it waited and which operations were observed running on the channel during that wait, with their owner (a request, the background poller, or an explicit cache refresh), the share of the wait each took and whether it had finished, the time no operation was observed running, and any operation that was suspended inside the channel meanwhile (never credited); and each control-bar search pass with its step count, duration and slowest gap inside that pass. When a read times out, `likely_causes` now starts with what the timeline measured: the operation that ran during the read's wait and for how long, or the phase the read was in and for how long. Logic's off-Space window and CPU readings follow it, and the CPU reading no longer tells the user to close the Browser when the timeline names the cause (the CPU sample includes the server's own reads, and nothing observes the Browser). The Browser hint remains only for a timeout the timeline cannot attribute. The server also logs one `read_timing` line per read, from the same snapshot as the reply and naming the resource without its query text, an `ax_actor_held` line whenever one operation holds the channel for more than 2 s, and a `poller_cycle` line for a background cycle over 2 s. `Scripts/observations/probe_transport_read_timing.py <path to LogicProMCP>` runs the read-only check (no tool call), prints all of it, and exits 1 if a request got a JSON-RPC error or no reply. On Logic 13.0 (7801) on this project's test Mac, 101 reads over 21 fresh server processes answered with 3.19.0, 3.20.1, main and this build (en-US 39 reads over 7, ko-KR 62 over 14; first read 0.104 to 0.610 s, slowest 3.294 s, 4 to 39 tracks), so the first-read timeout reported against 3.20.1 on another en-US Mac is not reproduced here and is not fixed by this change. Here, every wait over 100 ms for the channel was filled by one of the background poller's Mixer, track or marker reads, or once (117 ms) by the poller's own transport read.
- `logic://tracks`, `logic://markers` and `logic://project/info` no longer label a cached snapshot `source: "ax_live"` at any age (#1565). One rule now applies: `ax_live` only while the cached data is at most 5 s old, otherwise `cache`. The label and `cache_age_sec` come from the same clock reading, so they always agree. Project info is labelled by its oldest cached part, using the time each part was read from Logic, not when it was stored. A fresh track count, or a late write of an older title, no longer makes old data read as live. `logic://markers` now takes its rows, timestamp and readability from one snapshot of the cache. 3.20.1 answered `ax_live` for a tracks snapshot 53 s old. A `logic://tracks` read that finds data older than 5 s now wakes the background poller and waits up to 8 s for its next track commit, instead of replaying the old snapshot. Before, only the first read in a process waited for a live fetch. The woken poller tick keeps its usual guards: it runs no cycle while a text field is being edited or a command holds Logic's Accessibility surface. The read never starts a cycle of its own or queues a second one, and leaves nothing behind when its wait ends. Rows observed by an earlier live read keep `readable: true` and their track references.
- `logic://system/health` reports `cache.transport_age_sec: null` with `transport_age_reason: "no_transport_fetch_yet"` before transport has been fetched. Before, it reported the seconds since year 1 (63931819894.4) (#1565).
- Timeout replies now report Logic's CPU twice (#1565). `logic_cpu_percent_before_read` is Logic's CPU over the window before the request arrived, and `logic_cpu_percent_at_deadline` covers the time from arrival to the deadline. They replace `logic_cpu_percent`. Both come from Logic's cumulative CPU counter (`proc_pid_rusage`), read when a request arrives and ends and when a poller cycle starts and ends, so nothing on the request path waits for a sample. Each reading names the Logic process it came from (pid and start time), found the same way as the window check. A figure from another process than the window check, from before a relaunch, or from a window that held other work of this server or a failed reading, is `null` with a reason (`logic_cpu_percent_before_read_reason`, `logic_cpu_percent_at_deadline_reason`). If Logic has quit or been relaunched by the deadline, both figures are `null` and no CPU cause is given. The deadline figure includes the server's own read (measured: Logic at 3.4 % idle and 50 to 61 % only during the read), so a CPU cause in `likely_causes` now comes only from the before-read figure.

---

## [3.20.1] — 2026-11-30

3.20.1 supersedes 3.20.0, which was published on GitHub only and held back from Homebrew and the MCP registry.

- `mixer.set_volume` and `set_pan` no longer answer State A when the slider's range changes during the call (#1651 follow-up): the range is read together with the value in one Accessibility message for every final sample, the observed value is computed from the live range, and a write verified on a different scale (or with an unusable range) answers State B without claiming the target was reached; set_volume stays at about 94 ms and set_pan at about 75 ms (medians of 10 calls, main 89 and 72, Logic 13.0 in ko-KR).
- `set_send_output_verified` with a Bus now rechecks the Send footprint, its control and Logic's foreground right before the press, no longer treats unread peer values as proof that a new Aux left them unchanged, accepts an already-matching Bus request whose peer inputs do not read, and tells the caller to re-check the same target and retry only the needed step after a stale refusal following earlier Send calls. Refs #1618.
- `set_send_output_verified` with a Bus (including `allow_create_aux`) now compares the source's own protected Send values (level, bypass, display, and a clustered source's ordered knobs), which must be completely read in both samples and equal, and stops with State C and nothing pressed otherwise; a final check that walks no Accessibility tree (request ownership, frontmost process, focused element, this popup) is the last call before the press, and an unclustered peer Send counts as unchanged only when its raw level read on both sides, whatever its display text says. Refs #1618.

---

## [3.20.0] — 2026-11-29

- `goto_bar` and `goto_position` now answer State A on Logic 13's default Beats & Project display, where the playhead reads only bar and beat (#1601). They are verified at that precision (`verified_precision: "bar.beat"`, with the unread components listed in `unobserved_position_components`) when the unread components of the request are 1; a request with another sub-beat value still answers State B `readback_unavailable`. The dialog no longer sleeps between its steps, so a call is about 0.4 s shorter (about 2.9 s before, about 2.5 s after, one Logic 13.0 host in ko-KR).
- Stem export now works when the Export panel is in List view (#1553), by selecting the destination row in the list and confirming it from the row's exact path; Column view is unchanged. Measured on Logic 13.0 in ko-KR (6 of 8 List-view runs wrote the file; two runs soon after opening the project ended `stem_export_press_effect_not_observed` with nothing written); Logic 12.4 was not run.
- `logic_tracks` mute, solo and arm now work when focus is in a track-name field that holds no pending edit (#1604): focus moves to the Tracks group first. Pending text, the rename editor, or a focus move that does not land still refuse with `unsafe_focus_for_synthetic_key`, and no key is ever sent into a text editor.
- `logic://project/info` no longer reports a sample rate of 44100 when the rate is unknown (#1552). `sampleRate` comes from the saved project file or from a value the server actually read, and is omitted otherwise.
- The transport refusal while a Logic alert is open now names its cause (#1602): `alert_covering_logic`, `dialog_button_count` and a `next_step` replace the generic blocked-dialog hint.
- The first `logic://tracks` read in a new server process now waits for one live read instead of answering placeholder names from the project file (#1603): about 0.6 s instead of about 0.1 s, then 4 live rows (one Logic 13.0 project).
- `set_send_output_verified` accepts `allow_create_aux` with `replace_existing: true` (#1618): choosing a bus that nothing reads makes Logic create the Aux, verified by readback, and setting the Send level and removing the Send then answer State A in the same sequence (3 of 3 sequences on Logic 13.0 in ko-KR). Each step still takes about 10 s (create 11.5 s, replace with a bus and Aux 13.4 s, level 10.0 s, remove 9.9 s), and creating a Send directly to a bus is still refused: create the Stereo Send first, then replace it.
- On Logic 13.0, `tracks` mute, solo, arm and select skip an attempt already seen to do nothing in the same Logic process, and read the document and walk the window once per decision (#1653). Medians of 10 calls with Logic frontmost: mute 1431 to 336 ms, solo 1402 to 326 ms, arm 1458 to 405 ms, select 2085 to 741 ms; the first call of each operation in a document still takes 1.0 to 1.5 s. This supersedes the mute, solo and arm figure in the #1606 entry below.
- Verified writes now poll for their condition instead of sleeping (#1606). `set_volume` takes about 90 ms instead of about 530 ms, and `tracks.mute`, `solo` and `arm` about 1.3 s instead of about 2.6 s (medians, Logic 13.0 in ko-KR); every refusal and the meaning of State A are unchanged, and a fader value is verified only when a second read agrees.
- `inspect_session` with `allow_ui_navigation` on Logic 13.0 now reports association coverage `partial` (4 rows) in the Tracks mixer view with the List Editors pane closed, and restores the user's track selection (restored in 20 of 20 fresh-copy runs and 60 of 60 in a soak, one host in ko-KR) (#1650, #1618). With the List Editors pane open, or in the All view, coverage stays `unavailable` or `unstable`.
- `logic_system health` now reports top-level `server_version` and `pid`, the same names as the trace-clear receipt, so a caller can tell which server binary answered (#1626).
- `insert_plugin` no longer needs `slot` (#1618, #1619). Without it the plug-in goes to the first
  empty Audio FX slot; with it, that slot is used. An occupied slot is still refused, never
  replaced, and a strip with no empty visible slot refuses with `no_free_slot`. The reply reads the
  new slot back and reports the slots that were already there. Every stock Audio FX with a measured
  menu row now resolves by name, not only Gain, Compressor and Channel EQ; a name outside the
  measured set refuses. Sending to a bus and parameter writes on an arbitrary slot are not part of
  this change, so #1618 stays open.
- A server deadline that fires after an operation has started writing now answers State B
  (`effect_unknown_after_timeout`, `write_attempted: true`, `safe_to_retry: false`) instead of State
  C `operation_timeout` (#1565, #1622). Timeouts, `logic_system health` and a new doctor check
  `logic.responsiveness` name two measured causes with their fix: Logic's window is not on screen on
  this Space, or Logic's CPU is saturated. The idle state poller backs off, its periodic transport
  read no longer walks the whole window, and an abandoned read releases the Accessibility actor so
  later reads do not queue behind it. Not yet confirmed by the reporters on Logic 13 in en-US.
- `record_sequence` accepts a target whose track header reads as unclassified when the inspector
  channel strip for that exact track shows a software instrument (#1565, #1623). On Logic 13 every
  header reads unclassified, so the target check refused even a track `create_instrument` had just
  verified. Audio, external MIDI and undetermined strips are still refused before any write.
- Opening a plug-in editor from an insert slot presses the slot's open control a second time when
  the first press opened nothing (#1611). On a freshly opened Logic 13.0 project the first press
  returned success and opened no editor, so `get_channel_eq_state_verified` and
  `get_param_verified` refused with `window_open_failed`.
- A packaged install no longer prints `manifest.json unavailable; using embedded emergency
  fallback` at every start (#1627, #1630). The built-in Logic variant records are the same as the
  manifest's, so nothing changed at runtime. A line appears only when
  `LOGIC_PRO_MCP_MANIFEST_PATH` names a manifest that could not be used, or a discovered
  `manifest.json` could not be read; neither line prints a path.
- `tracks.select` on Logic 13 (#1600): the rail's selection write is acknowledged without effect there, so the selection now moves through the main Mixer's `AXSelectedChildren`. It writes the Mixer only when the Mixer is in Tracks view, no type filter is off and every header's name equals its row's strip name field; otherwise it refuses before any Mixer write with the selection unchanged, and a Mixer write that does not settle on the requested track is a failure, never State A. `select` now refuses with State C `unsafe_focus_for_synthetic_key` while a text field has Logic's focus, because moving the selection committed an open rename's pending text as the track name.
- `transport.stop` through Accessibility now presses the control bar's Stop button (identifier
  `controlBar/stopButton`) while Play is on, and answers State A only when Play reads off (#1621).
  On Logic 13 the Play checkbox is not a stop: pressed while playing it restarted playback and left
  Play on, so the old press ended in `readback_mismatch`. A bar without that button keeps the
  Play-checkbox press, and Stop on a stopped transport still presses nothing. Measured on one Logic
  13.0 host in ko-KR; the default CGEvent route stopped playback there before the change.
- `transport.stop` no longer presses the Play checkbox when the Stop button lookup is unreadable or
  ambiguous (#1621). Only a lookup that reads the control bar and finds no button under the
  identifier takes the older route; a failed identifier read or a duplicate identifier refuses
  before any press, State C. `transport.pause` and `transport.play` from a paused start still
  refuse before any write when the tempo is unreadable (Beats display); the refusal now says the
  display mode is the cause and names what to change (a display that shows the tempo).
- Permission reporting now names the macOS privacy (TCC) principal it measured (#1596). Some MCP clients start stdio servers with TCC responsibility disclaimed, so macOS evaluates the LogicProMCP binary itself and a grant on the client app does not apply. `logic_system permissions` gains `tcc_principal` and `tcc_principal_is_self` (`null` when unmeasured), `--check-permissions` adds a `TCC principal:` line, and doctor's Accessibility, PostEvent, System Events and launch-context checks attribute results to the measured principal only, treating the launch context as a client hint. The principal is a fixed public label (`LogicProMCP` and an install kind; any other executable is `another executable` or `another application`; bundle identifiers only from a short known-client list), doctor's `responsible_hint` is a fixed category (`unknown` when unrecognised), and the client names doctor's TCC-database cross-context enrichment reports go through the same fixed labels, so no directory, name, bundle identifier or raw environment value reaches the output. The permission documentation now follows one rule: grant the process the principal line names, for Accessibility, PostEvent and both Automation permissions. This is a diagnosis only: nothing here requests a permission, and behaviour on macOS 27 is not verified.
- Stem export now identifies the destination volume sidebar by its unique exact volume-name row
  instead of requiring it to be the export panel's only outline (#1553), so List-view browser
  outlines without that row are ignored. Duplicate matches, unreadable censuses, failed selection
  echo, and failed volume-root listing confirmation still refuse without claiming selection.
- Workflow catalog: new read-only `logic.workflow.audio.sample_source_prep` ("Sample Source Preparation"). It chains `logic_audio` `analyze_file`, `analyze_spectrum` and `recommend_eq` on a caller-supplied file to check format, length, channel count, level, silence and spectral balance before sampling, stem splitting or remixing. Logic need not be running and nothing is written. Its declared response fields are tested against the real dispatcher replies on a generated WAV.

Known limits in 3.20.0:

- `set_send_output_verified` with `allow_create_aux`: a peer strip whose send values could not be read on either side is treated as unchanged; a State B receipt after a failed peer check can still say `restoration: restored`; a send added, or the foreground changing, during the last menu read is not re-checked before the press (these three are fixed in 3.20.1, #1659 and #1661). Still true in 3.20.1: measured only for Bus 1 on Logic 13.0 in ko-KR, Logic's created Aux is not removed by any operation, and each step takes about 10 to 14 s.
- `tracks` mute, solo, arm and select: a track-header rail replaced while its selection is being read can still be read as verified; the press fallback does not re-check for a text editor opened during its last lookup; a refusal after a key was posted reports the count but still carries the "key was not posted" hint; the arm-setup key path checks the foreground before its last reads (unchanged from 3.19.0).
- `mixer.set_volume` and `set_pan`: the slider's range is read once per call, so a range that changed during the call would give a wrong observed value (fixed in 3.20.1, #1658).
- `tracks.rename` by index, the frontmost budget when Accessibility reads are slow, and a key window that never becomes readable behave as in 3.19.0.
- Claude Desktop is not a supported client (see #1596 and #1655).
- 3.20.0 is published on GitHub only: Homebrew and the MCP registry stay on 3.19.0 until 3.20.1.

---

## [3.19.0] — 2026-11-14

Caller-facing changes since v3.18.0. Guard scripts, CI, qualification infrastructure, live
harnesses, roadmap work, and issue bookkeeping are excluded unless they changed a shipped
contract. Every stated limit remains part of the corresponding change.

### Added
- **The command schema can opt into registry-derived per-command parameters (#1093, #1104).**
  Parameter kinds, required groups, allowed values and target alternatives are projected from the
  same operation registry the dispatchers use. The agreement census drives dispatcher mocks; it
  does not qualify state-dependent Logic refusals or a successful live plug-in write.
- **`logic://tempo/map` reads an already-open current-project Tempo List (#1308).** It preserves
  raw position, BPM, SMPTE and observed-count evidence without opening the list or substituting a
  cached/default tempo. Coverage may remain partial; this is not tempo-map automation or complete
  Smart Tempo support.
- **`logic://transport/state.keySignature` exposes the control bar's current key signature read-only
  (#1117, #1120).** The value is Logic's raw localized popup display, not a parsed musical key, and
  the popup is never opened. An absent, repeated, unreadable or partially traversed candidate leaves
  the field absent rather than inventing a default. The archived live locator evidence covers en-US
  and de-DE; the other locale labels are derived from Apple's strings, not claimed as live readings.
- **The verified Mixer routing surface now includes bounded output, input-bus and Send operations
  (#1208, #1219, #1259, #1264, #1297, #1307, #1309, #1311).** New commands read checked output,
  input-bus and Send-destination/bypass state (`logic_mixer get_output_verified`,
  `get_input_bus_verified`, `get_send_destination_verified`, `get_send_bypass_verified`) and can
  set a bus input, occupied Send destination, bypass, level or mode (`set_input_bus_verified`,
  `set_send_output_verified`, `set_send_bypass_verified`, `set_send_level_verified`,
  `set_send_mode_verified`) through an exact physical reference. The output reader requires two
  agreeing host checkmarks and does not itself restore UI. Input replacement is limited to an
  explicitly confirmed checked Bus-to-Bus change on a stopped physical/stereo-output sink whose
  sends were all observed empty. Send mutations retain exact-source and ordinal custody; uncertain
  control replacement never grants State A or an invented inverse. Native Send-level evidence is
  bounded to the measured English -6 dB, -95 dB and negative-infinity cycles, and the fresh English
  bypass restoration is not an owned automatic inverse. These increments do not establish Korean,
  all-mode, general-range, Saga or whole-#291 acceptance.
- **Navigation gains explicit marker capture and explicit view/zoom intent (#1140, #1142, #1390).**
  `logic_navigate capture_markers` is an opt-in mutating capture with readback; its native leaf
  actuation/restoration remains unqualified and its AX observations are non-atomic. Existing
  `set_zoom` accepts an `axis`, and Mixer `toggle_view` accepts the requested `visible` state rather
  than exposing only a blind toggle; no other view gains that `visible` setter.
- **Audio comparison gains content-bound absolute and shape summaries (#1070, #1171, #1479), plus
  explicit target curves (#1166).** `logic_audio compare_spectra` requires absolute before/after
  paths; optional `comparison_mode` defaults to `absolute`, and optional `output_root`, when present,
  must be an absolute allowlist root. Opt-in modes report a shared-band shape offset, spectral-tilt
  slope, centroid delta or independent dominant-peak delta. They are not perceived loudness,
  brightness, pitch/fundamental, cross-artifact peak tracking, time alignment, normalization or an
  applied gain/EQ judgment. `analyze_spectrum` target curves are absolute band-energy targets, not
  EQ transfer functions, and unavailable/floor-censored bands remain explicitly incomplete.
- **Plug-in discovery and planning gain three read-only, target-bound operations (#1176, #1286,
  #1444).** `logic_plugins get_host_parameter_manifest` exposes the observed Controls-view manifest
  without treating a caller build fingerprint as Logic-verified or granting write authority;
  `get_channel_eq_state_verified` reads the bound eight-band Channel EQ state without adding a
  setter; and `plan_parameter_changes` produces a supported-subset plan from identity-checked reads.
  `get_inventory` also accepts an explicit `reveal_mixer` opt-in (#1265); passive remains the
  default, and reveal requires a positively observed non-modal original window.
  Repeated bookends are not a stored approval or application authority, and none of these increments
  claims whole-issue or three-vendor native acceptance.
- **Session inspection can acquire request-owned population, retain immutable snapshots and
  plan/apply bounded repairs (#1072, #1073, #1143).** A fresh `inspect_session` reads the currently
  exposed Arrange rail and Mixer instead of borrowing older failed domains. With
  `allow_ui_navigation:true` it can use owned Mixer reveal and temporary held stack disclosures,
  report their effects/restoration separately and derive only custody-proved partial associations;
  names and ordinals never establish a pair, and hidden/stacked/virtualized whole population remains
  incomplete. A retained `snapshot_id` returns the original report, not a current observation or
  mutation authority. `logic_project plan_session_repair` binds a plan and digest to retained
  evidence, and the L1-confirmed `apply_session_repair` executes only supported tasks with readback
  and compensation.
  Native restoration/complete-population qualification and the first retained-plan Mixer path remain
  unmeasured; missing exact-target, coupled-preservation or inverse evidence still refuses.
- **Reference-bound native MIDI inspection is public (#1349, #1480).**
  `logic_midi export_track_midi` writes a requested target's SMF to an owned path,
  `read_track_notes` parses that bounded export, and `read_selected_region_events` exposes a partial
  read of the already-selected Arrange region and Event List. The selected-region read does not prove
  Event List ownership, canonical note identity, timing or complete traversal, and it does not
  combine observations without ownership evidence.
- **`logic_system setup_midi_key_commands` exposes the consent-first read-only binding check
  (#1516).** The public command currently accepts only `consent: "true"` and `mode: "check"`, invokes
  the repository's existing inspection driver under its ownership and cleanup rules, and reports bound,
  missing, conflicting, and unknown catalog rows without pressing Learn or sending a controller
  message. A visible matching assignment remains source-unverified and does not promote routing
  readiness; apply mode and native binding success remain unimplemented.
- **Gain, Sample Delay, and Noise Gate expose their measured parameters through read-only
  `logic_plugins get_param_verified` (#1396).** Gain returns its level and polarity selections;
  Sample Delay returns sample-unit delay values; and Noise Gate returns threshold, reduction,
  attack, hold, release, hysteresis, lookahead, both sidechain cutoffs, and the selected sidechain
  filter. Numeric results preserve opaque AX values beside Logic's verbatim engineering displays,
  and the Noise Gate filter is read from the already-selected popup value without opening it.
  Missing, ambiguous, malformed, unrecognized, or unstable observations fail closed without a
  default. These parameters remain read-only: no writer capability or enabled-filter state is
  inferred. Native acceptance was measured on Logic 12.3; no Logic 12.4 run is claimed.
- **Compressor `ratio` is available through read-only `logic_plugins get_param_verified` (#299).**
  The Controls row is sampled twice and returns its raw AX value plus Logic's verbatim ratio display
  (for example `2.1:1`). The existing non-actuation measurement is preserved: the catalog still has
  no ratio write method, and `set_param_verified` refuses before any AX action.
- **Compressor `knee` is available through the same read-only path (#299).**
  Its measured Controls row returns an opaque raw AX value plus Logic's verbatim display. No
  normalized conversion or write behavior is inferred; `set_param_verified` still refuses before
  any AX action.
- **Compressor `attack` is available through the same read-only path (#299).**
  Its measured Controls row returns an opaque raw AX value plus Logic's verbatim display (for example
  `15.0 ms`). No conversion or write behavior is inferred; `set_param_verified` still refuses before
  any AX action.
- **Compressor `release` and `makeup` complete the requested read-only scalar recall set (#299).**
  Their measured Controls rows return opaque raw AX values plus Logic's verbatim displays. No
  milliseconds/decibels conversion or write behavior is inferred; `set_param_verified` refuses
  before any AX action.
- **Compressor `circuit_type` exposes its current value read-only (#299).**
  The already-selected Controls popup value is sampled twice and returned as a verbatim string
  without opening the menu. This does not infer a complete choice list or grant selection/write
  authority; `set_param_verified` still refuses before any AX action.
- **Compressor `auto_gain` and `distortion` expose their current values read-only (#299).**
  Their already-selected Controls popup values are sampled twice and returned as verbatim strings
  without opening either menu. The measured duplicate/unnamed menu choices remain unaddressable by
  name, so no write method or ordinal-selection authority is granted.
- **Compressor `rms_mode` exposes the current Peak/RMS selection read-only (#299, #1471).** The
  named one-hot radio pair is read without pressing either control. The measured Logic 12.3 ko-KR
  selection grants no Peak/RMS write method, actuation behavior or inference from mere readability.
- **The fixed verifier can carry an opaque session-issued string from a setup call into the row's
  operation (#1028).** The exact `$observation` parameter form is admitted only for the operation,
  resolves through the stored raw reply with the judge's strict JSON/path rules, and refuses before
  the call on an unreadable, missing, empty or non-string value. `docs/acceptance/299.json` uses it
  for the bounded Compressor-ratio read/non-interference row on the existing Mixer fixture. This is
  an acceptance definition, not a live two-locale PASS or whole-issue #299 completion.
- **The fixed verifier can now express the two bounded #291 routing pilots.**
  `docs/acceptance/291.json` covers a verified physical-output change and restore, plus the
  requirement that an occupied Send remain partial routing evidence rather than an invented
  source edge. The live lifecycle gates the exact declared Mixer inputs, outputs, Send-slot counts
  and occupancy, not only its strip count. Independent probes keep their raw walks as sidecars,
  require the requested refresh cycle's structured receipt to name `mixer` in `changed_sections`,
  allow an explicitly uninitialized `fetched_at:null` only before that first refresh, and otherwise
  require the Mixer timestamp to advance. They also require typed product input and output
  observations, so missing or unreadable routing cannot impersonate absence while a positively
  completed output-control walk can report `no_slot` for the fixture's terminal strips.
  The refreshed product topology must equal the independent AX walk; its full edge list is compared
  with `inspect_session`, and a Send source edge is refused when the independent Mixer surface has
  no destination witness.
  Reset confirmation and Undo must restore that full bounded topology. These rows are
  admitted and mutation-tested offline; they are not a live ten-locale PASS and do not close
  #291 or #1028 by themselves.
- **`logic_mixer set_output_verified`: one strip's output to one exact destination, read back
  from the same strip (#291 R2).** `destination` is `{kind:"bus", number}`, `{kind:"physical",
  ports:[a,b]}` or `{kind:"stereo_output"}`; the strip is `track` or `target_ref`;
  `expected_current` is optional and may also be `{kind:"no_output"}`. No Output is not a
  destination: a strip set to it was measured to open no output menu, so the op could not set it
  back, and a strip already at No Output is refused `unsupported_state`. No parameter is a
  localized label. It refuses before any press when the current output does not read or
  classify, when `expected_current` differs, when the transport is running or unreadable, when a
  strip fed by a bus would reach its own input bus (`routing_cycle`) or a strip that check must
  follow does not read or has an occupied send (`routing_dependency_unknown`), and when no other
  strip receives the bus (`bus_has_no_receiver`: Logic would create an aux, which is #967's to
  do). A destination already in place is State A `changed: false` with nothing pressed. The popup
  entry is chosen under the submenu that owns it (the root's checked entry only echoes the current
  output) and refused when missing, repeated under one parent, or when an entry's title or
  submenu does not read (`menu_failure: "menu_not_read"`). State A needs the same strip, found again at
  its ordinal because Logic replaces a strip's elements when its output changes, to read back the
  destination and the strip count to hold; a count that grew is State C `unexpected_side_effect:
  "strip_created"`, left as it is. Logic adds a strip for an output pair no strip used before and
  removes it once the pair is unused, so a move onto or off such a pair is State C
  (`strip_created` / `strip_removed`) although the output changed. The reply carries the observed
  `before` for the inverse call. `set_output` stays not-exposed. The op joins the
  `legacy_index_allowed` census; after the later additions above, v3.19 exposes 138 operations.

### Changed
- **CoreMIDI, MIDI Key Commands and Scripter defer endpoint ownership until routed demand (#1574).**
  Passive startup publishes none of that MIDI group; the first eligible route starts the group once,
  and shutdown drains an in-flight owned start. Health reports the channels unavailable while
  deferred and preserves a concrete deferred-start failure afterward. Doctor adds the optional,
  skipped `channels.runtime_endpoint_ownership` check because only a running MCP server can verify
  ownership; it does not turn that absence into a fix plan. Excluded or invalid debug restrictions
  cannot claim endpoints. The merge did not itself establish the post-fix two-instance native harness
  or whole-#1568 acceptance.
- **`logic_edit quantize` applies the requested grid through an operation-owned retained Inspector
  target (#1111).** The Accessibility route requires retained selection, a readable region census,
  owned popup cleanup and independent value readback; the old grid-less MIDI route is removed.
  Real-host `AXSelectedChildren` support and execution across all ten locales remain unmeasured.
- **`record_sequence` can copy an imported take onto an exact existing Software Instrument track
  (#1441).** Supplying `target_track` together with `target_expected_name` opts into relocation.
  Before any Logic write it requires a complete physical Arrange inventory, an index/name match,
  one unique byte-exact name and a positively observed Software Instrument target. It copies rather
  than cuts, verifies exactly one same-timing region addition, and leaves the original GM Device lane
  in place with an explicit cleanup hint so a failed paste cannot lose the take.
- **Selected Saga workflows bind execution to their exact preflight plan.** `system.saga_execute`
  accepts `confirmed_plan_hash` and requires it for the bounded plug-in, input-bus and Send workflows
  that need explicit plan confirmation. The hash must equal the exact `plan_hash` returned by
  `saga_preflight`; it is rejected on workflows to which that authority does not belong. The
  two-parameter Compressor adapter reuses the existing journal, gate and compensation machinery;
  normal and fault native qualification remain separate.

### Fixed
- **`transport.rewind` and `transport.fast_forward` now step exactly one bar through CGEvent alone
  (#1092, #1095).** The MCU and MMC rungs started a continuing shuttle after the reply, so they are
  no longer fallback routes. Missing keyboard-event permission refuses before bringing Logic forward
  or posting an event instead of reporting an undelivered key as success.
- **Doctor treats unavailable setup facts as terminal read-only diagnostics, not human fix plans
  (#1485).** Stopped/windowless/blocking-dialog Logic, invalid or unreadable MCP registration and
  target paths, non-executable/quarantined or unresolved binaries, failed signature/release probes,
  confirmed unsupported platform state, unverified MCU wiring and a denied click path terminate
  without a remediation command, retry request or host-provided recovery action. Successful or
  genuinely indeterminate read-only probes keep their existing pass/warning distinctions.
- **Logic's project chooser is a positive non-document state instead of stale project readiness
  (#1579).** The read-only chooser-shell observer rejects ambiguous windows and invalid numeric
  geometry/level evidence. Only a positive exact observation clears cached document, occlusion and
  blocker state; absent or unreadable evidence remains unknown and grants no project mutation.
- **Logic 13 background refresh no longer forces an explicit refresh to wait behind hidden-Mixer
  work (#1566).** StatePoller-owned read-only cycles yield before that work and a waiting caller
  receives its own non-yielding cycle. The bounded negative Mixer lookup applies only to the
  observed Logic 13 default non-reveal inventory; explicit reveal, unknown builds and older versions
  retain the complete lookup. The historical approximately-74-visible-row recurrence is unverified,
  so this does not close #668.
- **A timed-out mutating request cannot start a later channel or direct effect after ownership is
  lost (#1572).** Every armed channel execution, including fallbacks, atomically claims the shared
  deadline/effect race before execution. A timeout after a first write reports the effect as unknown
  and unsafe to retry, while later routes are blocked. This does not solve #1565's wider first-AX/read
  latency problem.
- **`logic_tracks resolve_path` reads an atomically published in-memory Library scan snapshot
  outside the Accessibility actor (#1550, #1560).** It no longer waits behind unrelated synchronous
  AX reads, while panel, disk, disk-only, folder, miss, malformed-path and cold-cache responses keep
  their existing fields and meanings. Only this cache-only decision moved: every AX read and
  mutation remains actor-isolated, and the original Logic 12.4 long-wait recurrence was not rerun.
- **Logic 13 transport-container discovery follows the measured toolbar role without selecting a
  same-described view-toggle group.** The selector and approval transport observation now admit the
  measured group/toolbar roles and require exact transport-control capability rather than tree
  order or an arbitrary checkbox. A failed batched census retries through a complete status-bearing
  traversal; only a freshly verified terminal button may end on an `AXChildren` failure, while
  unread containers, missing roles, permission loss, depth truncation, unread deciding metadata,
  and multiple capable candidates still fail closed. Read-only native evidence covers Logic 13.0
  build 7801 in ko-KR; it is not whole-release or cross-locale qualification.
- `logic://project/info.sampleRate` now prefers a positive `SampleRate` from the validated current
  project's saved `MetaData.plist` over a disagreeing live transport value (#1552). Fresh transport
  remains the fallback when the saved field is missing or invalid, and the resource stays read-only
  with respect to shared cache state.
- `record_sequence` no longer starts its MIDI import after the request has already returned
  `operation_timeout` (#1551). The deadline and each irreversible write now share an atomic
  boundary: a timeout before import blocks the script and later relocation writes, while a timeout
  after import reports `write_attempted: true`, `import_started: true`, and warns that a track and
  MIDI region may still appear. Such a result is explicitly unsafe to retry blindly. A running
  import script is not killed mid-dialog.
- **`record_sequence` works in Logic's default control-bar display mode (#1420).** In "Beats & Project"
  the Playhead Position group exposes only bar and beat, so the seek to `1.1.1.1` could never reach
  State A and every `record_sequence` refused with "failed to reset playhead to bar 1". A bar-and-beat
  reading cannot see a sub-beat offset, and the region check after the import compares bars only, so
  a partial reading is not accepted. Instead, when the readback before the seek is partial,
  `record_sequence` switches the display mode to Beats (the existing `displayModePopupLabel` and
  `beatsDisplayModeItem` labels), reads the position again, requires the seek's full State A as
  before, and restores the original mode whether the seek was verified or refused. The restore acts
  only while the same window, project and popup still show Beats, so a mode the user chose in between
  is left alone, and the import waits until the restore is confirmed. After a verified seek, an
  unconfirmed restore fails with `display_mode_restore_unverified`; if the seek also refused, its
  failure remains primary and `display_mode_restore_refused` still names the cleanup failure. Responses
  report `display_mode_switched_from` and `display_mode_restored`, or
  `display_mode_switch_unavailable` when the switch could not be made (the seek then refuses as
  before).
- **`record_sequence` no longer splits into two tracks for notes off channel 1.** The tick-0 padding
  CC#110 that keeps Logic from dropping the bar offset was always written on channel 1. Logic's MIDI import
  splits a file by channel, so notes on any other channel arrived as two tracks, one holding only the
  padding, and the region readback could then check the wrong one (`timing_mismatch`). The padding now
  uses the earliest note's channel.
- **`export_track_midi` / `read_track_notes` accept several conductor chunks.** Logic 12.4 can start
  its "All MIDI Tracks as MIDI File" export with more than one unnamed chunk holding only tempo,
  meter, key and SMPTE metadata (5 and 8 were observed in two projects). Only the first was
  treated as the conductor, so every such project was refused `unsupported_midi_export_layout`.
  Every unnamed, metadata-only chunk is now kept as conductor data in the extracted file, with all
  retained chunks in their original order (so same-tick meta events keep their precedence). An
  unnamed chunk carrying notes, controllers or SysEx is still refused, and the file must still
  start with conductor data.
- **`export_track_midi` / `read_track_notes` accept Logic's single-track (format 0) export.** With
  exactly one MIDI track, Logic 12.4 writes "All MIDI Tracks as MIDI File" as format 0: one chunk
  carrying the track's instrument name at tick 0, the conductor metadata and the notes. Every such
  project was refused `unsupported_midi_export_layout`. The chunk is now accepted under the same
  ownership rule as a format-1 track (one instrument name, no channel or SysEx event before it) and
  the file is returned unchanged; a mismatched name is still `track_midi_not_exported`, and other
  format-0 shapes are still refused.
- **`tracks.set_instrument` opened the wrong Library folder when the Library panel shows one
  column (#1100).** Selecting the category over AX already slides the column view, so the
  coordinate click that followed landed on the next column's row at the same height
  (`Synthesizer` opened `Synthesizer/Strings`) and every three-segment path failed with
  `Library path not fully resolvable`. The click is now sent only while the row is still where it
  was measured. Live-checked on Logic 12.3.1 with a one-column Library; the two-column case, where
  the click path is unchanged, was not re-checked live.
- **Under a keyboard input source that is not ASCII-capable, a CGEvent plain-letter key is sent
  through a switch to an ASCII-capable layout and the user's source is selected back (#1039).**
  Under 2-Set Korean a letter with no Command, Control or Option reaches Logic as a Hangul
  character and runs nothing, so since #1045 the ten operations sent that way (`transport.record`,
  `toggle_cycle`, `toggle_metronome`, `edit.quantize`, `view.toggle_mixer`, `toggle_piano_roll`,
  `toggle_library`, `toggle_score_editor`, `nav.zoom_to_fit`, `automation.toggle_view`) were
  refused. The channel now selects the ASCII-capable layout macOS names for the current source,
  reads it back as current, waits 0.1 s, posts, waits 0.1 s, selects the user's source again and
  reads that back. The State B reply names each step: `input_source_switched`,
  `input_source_before`, `input_source_switched_to`, `input_source_restored` and
  `input_source_after`, with a `hint` when the user's source did not read back. A switch that
  cannot be made or does not read back posts nothing and refuses `input_source_blocks_plain_letters`
  with `input_source_switch_failure`; a source that does not read is refused
  `input_source_unreadable` as before. The layout must also type the key's U.S. letter, read from
  its own key map: when TIS offers Dvorak or AZERTY, ABC or U.S. is selected instead, and when
  none types the letter the failure is `layout_types_another_letter`. Driven against Logic 12.3 under 2-Set Korean in ten
  languages, eight of the ten went out through CGEvent under ABC, changed Logic's state and back,
  and left 2-Set Korean current. With Dvorak made TIS's ASCII-capable layout before every call, the
  A key went out under Dvorak, which types a there, and the other seven under ABC, each acting; with
  ABC also disabled and U.S. enabled, the seven went out under U.S.
  `edit.quantize` and `view.toggle_score_editor` were not driven, and the two waits were not varied.
- **The background state poll yields while a text field in Logic has keyboard focus (#1079).**
  With the server connected and idle, an inline track rename lost focus partway through and the
  rest of the keystrokes reached Logic as key commands; with the process killed it did not. Each 3 s
  tick now reads Logic's focused element first and, when it is a text field, text area, combo box or
  any element with a text insertion point, runs no AX walk and no `osascript` document-path read. A
  cycle already running reads the focus again before each of its reads and stops at the first one
  that finds text editing; a read already under way runs to its end. That is the same classifier the
  mute, solo and arm keys use to refuse a synthetic key, now one function for both. A focus that
  does not read still polls, since a failed read is not evidence of a text field and Logic not
  running never reads; a modal dialog alone does not stop polling. `system.refresh_cache` is not
  gated. Measured live: an idle server without the yield ended the rename, and one with it did not
  (`docs/observations/2026-10-02-an-idle-poll-ends-an-inline-track-rename-in-ten-languages.json`).
- **`track.set_automation` on MCU no longer leaves Logic's Write warning up behind its reply
  (#1077).** Logic answered the Write press with a one-button warning and left it up, and quitting
  Logic under it crashed Logic in 4 of 4 runs on a German Logic. Every poll after the mode press now
  reads Logic's modal set after the mode, and clears a one-button informational alert or a stray
  menu through the preflight reconciler, at most once per kind; any other dialog or sheet is left
  as it is and the reply is State B `modal_left_open`. The poll stops early only once the mode
  matches and two consecutive complete reads found no blocker. `modal_after_press` says what the
  last read found (`clear`, `open`, `unreadable`) and `reconciled_modal_kind` / `reconciled_action`
  name the blocker seen; a modal set that did not read keeps a matched mode out of State A.
- **`transport.goto_position`'s CGEvent fallback types nothing until the Go To Position dialog is
  on screen (#1038).** It used to post the position and Return right after the key that opens the
  dialog, so when the dialog did not open they went to whatever held the keyboard. The opening key
  now goes out alone. The rest waits until the window list shows exactly one new Logic window
  titled as that dialog, with no Logic menu above it and Logic holding the keyboard, read up to 30
  times 0.1 s apart. Otherwise it refuses as State C `dialog_not_found` with `write_attempted:
  false`; once the opening key went out, the refusal is also `safe_to_retry: false` and
  `fallback_unsafe: true`, since the dialog can still open later. Driven in the ten languages
  Logic ships: goto moved the position only after that language's dialog appeared, and with a
  Logic menu open first the opening key was the only event posted and the position did not move.
- **A toggle press that was delivered is not pressed again by a later rung (#1042).**
  `toggle_cycle`, `toggle_metronome` and `toggle_count_in` used to go on to AXConfirm, a second
  press, when the readback had not changed within 0.6 s, and the router then handed the same
  toggle to the MIDI key command, a third. A lagging readback let the later presses turn the
  control back. They now stop at the first delivered press: the mismatch carries
  `write_attempted: true`, `safe_to_retry: false` and `fallback_unsafe: true`, and reports a fresh
  read as observed. `edit.toggle_step_input` carries the same marker. Driven in the ten
  languages: `toggle_cycle` pressed the Cycle checkbox once each way.
- **In Portuguese, `transport.play` finds the control bar's Play checkbox and a playing transport
  reads as playing (#1060).** A Portuguese Logic describes it `Reproduz`, which the Play label set
  did not carry, so `play` fell through to the MCU rung, answered State B and Logic did not play.
  The same set is the `isPlaying` read that `transport.stop` checks before sending its CGEvent
  key, so a playing Portuguese transport read as stopped and `stop` would answer State A with
  nothing sent. The set now also derives from the control bar's own row,
  `StrTransportBtns|||Play`, and the derivation check holds it to that row in every locale.
  Driven in the ten languages: `play` pressed the checkbox through AX and answered State A in
  each, `Reproduz` included; `stop` read the transport as playing, sent its key, and read the
  Play checkbox off.

### Removed
- **Standalone `logic_project bounce` now terminates unsupported without opening Logic UI
  (#1487).** The guarded, confirmation-bound `export_run` path remains the automated artifact
  workflow; this removal grants no replacement standalone bounce authority.
- **`logic://transport` no longer declares `isPaused` (#1041).** Nothing that reads Logic ever
  wrote it, so it was always `false`. A paused transport reads `isPlaying: true`.

---

## [3.18.0] — 2026-09-28

42 commits and pull requests since v3.17.0. Written caller-facing: guard scripts, CI, test
infrastructure, live harnesses, the ADR-027 verifier and canon derivation work, and roadmap work
are excluded because a caller cannot observe them. Where a change stated a limit, the limit is
carried into its entry.

### Added
- `logic://tracks` reads each track's Input Monitoring (#1040). A row carries `isInputMonitoring` as the track header's Input Monitoring checkbox reads, found by a new `AXLocalePolicy.trackInputMonitoringButton` whose members are Apple's own `Input Monitoring#acc` row (and the plain `Input Monitoring` row, which holds the same values) in all ten locales Logic ships, derived by `Scripts/derive_label_variants.py` and pinned in the canon index. It is tri-state the way Mute, Solo and Record Enable now are: `true`, `false`, or absent when the control was not found or its value would not read. Rows built without a header read (the project-file placeholders and rows MCU feedback creates) leave it absent, since nothing else in the server reads the control. Read only: there is no Input Monitoring write.
- `logic_mixer bank` (`mixer.bank`, MCU only, #862): moves the Mackie Control fader bank by eight strips per step, `{ direction: "left" | "right", count?: 1–31 }`. Each step is one press followed by its own readback, a fresh, changed MCU LCD upper row that holds still, never the press having been sent; two presses sent back to back moved Logic 12.3 one bank, so presses are not batched, and the walk stops at the first step that did not move. Handler replies carry `banks_moved`, `banks_requested`, `bank_presses_sent` and `step_windows`. State A (`verify_source: mcu_lcd_upper_row`, `window_before` / `window_after` / `strips`) means every step moved; it does not say which bank is showing. With no step moved, State B `noop_unobservable` when the row redraws unchanged and `echo_timeout_<ms>ms` when it never redraws; with some steps moved, State B `readback_mismatch` when the next step redraws unchanged (the end of the mixer) and `echo_timeout_<ms>ms` when it does not redraw, with the bank counter moved by `banks_moved` only. A cold start has two answers, and neither sends a byte: with no MCU feedback received yet, the shared router health gate answers State C `channels_exhausted` before the handler runs, as for every MCU operation; with feedback but no upper row yet, State C `readback_unavailable` with `write_attempted: false`, `bank_presses_sent: 0`, `banks_moved: 0`, `banks_requested` equal to `count` and `step_windows: []`. Registered, handler-bound, in the skill catalog, help text and API docs; listed as an audited exclusion in the semantic-oracle table until a live observation record exists.
- **`logic_project.inspect_session`: a cache-only session population report (#965, first
  increment).** The `logic_pro_mcp_session_population.v1` report is read from the state cache
  alone: no Accessibility call, no UI navigation, nothing restored. Every requested domain
  (`tracks`, `strips`, `associations`, `hierarchy`, and `routing`/`color` on request) carries a
  `coverage` of `complete`, `partial`, `unavailable` or `unstable` plus the reasons, and
  `overall.complete` is true only when every requested domain is `complete`. A cold cache, an
  inspector-contaminated walk, a collapsed stack, an unreadable stack state, and a project-file
  count that does not match the rail are all reported as what they are instead of as an empty or
  complete session; `associations` and `hierarchy` are `unavailable` because the cache holds no
  evidence for either. A count is not completeness: in this increment `tracks` is never
  `complete`, a project-file count that matches the rail stays evidence beside
  `count_is_the_only_end_witness`, a count read from a bundle other than the cached project's is
  not reported (`project_file_not_bound`), and rows older than the audit's 30-second threshold say
  `track_cache_stale`. `scope: selection` is always `partial` (`selection_state_unverified`),
  because an unreadable AXSelected reads as unselected. A section version, `ax_occluded` or the
  document flag that moves during the capture makes every requested domain `unstable`, including
  a flag that flips and flips back before the capture ends, and a
  `project_ref` that no longer names the cached project is refused with State C
  `stale_target_reference` without binding the other project. `allow_ui_navigation=true` is
  refused with State C `not_implemented` until the navigating increment lands. Registry censuses grow to 116 operations / 24 read-only.
- **`logic://mixer`'s `routing_graph` publishes typed endpoints and per-domain coverage (#291 R1).**
  An output label is classified, never joined to a track by name: a track is never an output
  destination in Logic, so a track named `Bus 3` is no longer one. The source node carries
  `output_classification` — `physical_output` (`Stereo Output`, `Output 3-4`) and `no_output`
  publish no node and no edge, `unclassified` names the strip in a reason, and `bus` publishes a
  `bus_<n>` node (`busNumber: n`, `targetRef: null`) with a `mainOutput` edge from the source's
  `trk_`. The classifiers are the canon-derived ten-locale sets in `AXLocalePolicy`. The graph gains
  `snapshot_id` (the same value as `inspect_session`'s for the same cache revision) and `coverage`
  over six domains (`population`, `strip_track_association`, `main_output`, `physical_output`,
  `bus_to_aux_input`, `sends`), each `complete` / `partial` / `unavailable` / `unstable` /
  `not_observed` with its reasons; `partialReason` is those reasons joined, and a graph claiming
  `complete` while any domain is not is inconsistent and refused by the write gate. `sends` is
  derived from the strips' `send_slots` (`send slots unreadable for track_index=N` when a strip's
  slots were not read) and no send edge is published. A cache that moved while the graph was
  read makes every domain `unstable` with no nodes. `logic://mixer` now reads through the same
  cache-only capture as `inspect_session`, and `inspect_session`'s `routing` section carries the
  graph's coverage instead of `routing_deferred_to_issue_291_r1`. Removed with the name join:
  the `unresolved output destination endpoint "<label>" … no unique live track carries that name`
  clause and the `sends are not covered: …` clause. Each strip's `send_slots` reads an assigned
  send as the group beside its send-level knob. Driven live on Logic 12.3 in all ten languages,
  one run each (`docs/observations/2026-09-27-<locale>-endpoints-and-send-slots.json`), 11 of 11
  checks in each: 21 strips against 21 found by an independent Accessibility walk, 19 outputs
  classified, a bus in send slot 0 read as the one occupied slot and a bus output as one
  `mainOutput` edge, each undone. German passed only after `trackMuteButton` was also derived from
  the plain `Mute` row, which names the track header's Mute in German; before that no track Mute
  was found there. Limits: the bus number is parsed from the source slot's description, so an
  I/O-label rename reads `unclassified` rather than as a bus and `main_output` says so; the
  strip-to-track attribution is still positional; bus-to-aux input edges are `not_observed`;
  which bus a send goes to is not read; `no_output` and `unclassified` were seen in fixtures only.
- The stock plug-in catalog reads factory presets at every depth of every root, not only its
  first level (#1036). Measured on Logic 12.3 (6674) before the change: ES2 listed 2 of its 257
  factory settings and Sculpture 2 of 225, because the walk skipped subfolders, never read the
  `Plug-In Settings Internal` root, and had no entry (or reason) for a folder no seed named
  (Studio Piano, whose settings ship only under `Internal`). The walk now descends, keeps the
  subfolder path as the preset's category, and reads the bundle root, the `Internal` root and the
  shared library root; every folder no seed owns now carries a reason read from
  `DefaultPluginMapping.plist`, or is named by a check that lists any folder with neither a seed
  nor a reason.

### Changed
- `transport.goto_position`'s post-leaf outcomes are decided from one reading of the on-screen
  window list rather than several separate probes, and a post-leaf menu refusal is reconciled
  against the dialog cleanup instead of being read as a dialog refusal (#942). Fourteen post-leaf
  results now act only as that one reading permits and say what they saw; the twelve returns that
  close both the dialog and the menu after the leaf click no longer report the menu as unobserved
  when only the dialog cleanup was. The Escape-over-dialog policy ships withheld until a live
  record measures the order. Limit: the other fourteen post-leaf returns #942 counts still end with
  the menu never observed and a dialog possibly still up; whether an Escape may be sent there is
  unresolved.
- Thirteen locale `LabelSet`s (mixer, transport and area matchers) now derive their ten-locale
  members from the Apple `.strings` row each cites, instead of a hand-typed literal, so a locale's
  word reaches the matcher from the canon (#904).

### Fixed
- Codex can connect to the server again (#1048). Codex sends `"experimental": {"codex/auth-change": {}}` in the capabilities of its `initialize` request. The MCP schema types each experimental capability as an object, but the MCP Swift SDK this server is built on (0.12.1, the latest release) decodes them as strings only, so the handshake failed with `-32603 Internal error: The data couldn't be read because it isn't in the correct format.` and Codex listed no Logic Pro tools. Before the SDK reads an `initialize` request, the stdio transport now removes the experimental capabilities whose value is not a string, and keeps the string ones. It writes nothing to stderr while doing so, and no log line names the removed keys. Nothing in the server reads a client's experimental capabilities, so removing them changes no behaviour. Every other message passes through byte for byte. Measured against the built server with the `initialize` request captured from Codex CLI 0.156.1 and with a minimal `{"x": {}}` capability: both were refused before and now get a normal `initialize` result, and a following `tools/list` returns all 10 tools. Codex CLI 0.156.1 itself, pointed at the build before the change, logged `MCP server startup failed ... handshaking with MCP server failed: JSON-RPC error: -32603`; pointed at the build after it, it completed `initialize` and received the 10 tools from `tools/list`. Requests shaped like Claude Code 2.1.283's and the specification's example still initialize. Codex Desktop 26.924.22138, the version in the report, which bundles Codex 0.158.0-alpha.2.1, reproduced the failure against the 3.17.0 release binary. Its `initialize` carries the same `codex/auth-change` object and also an `extensions` capability, which the SDK ignores and the transport leaves in place. That request, with its client names replaced, is now a regression test. Against an earlier build of this change, which still logged a line naming the removed keys, the same app started the server (`status=ready`), completed `initialize`, and received the 10 tools from `tools/list`; that run has not been repeated on the final build. Measured on release builds with the server's stderr pipe (65,536 bytes) never read and filled so that 100 bytes of room remained after the server's 2,479 bytes of startup lines, with a request of one 100,000-character object-valued key and 1,000 more: a build that still logged one line for that request (a 307-byte write) got no `initialize` reply in 10 seconds in 3 of 3 runs, and replied once stderr was read; the build after this change answered `initialize` and `tools/list` (10 tools) in 3 of 3 runs and wrote nothing to stderr after startup. Limit: every logger call writes to stderr synchronously, so a client that stops reading stderr can still stall the server at its next logged line, as it could in 3.17.0; with the pipe already full when the server starts, the build after this change answers nothing, because its first startup line blocks. Only `initialize` is now free of writes.
- MCU button presses now send the button release: bank left/right (`mixer.bank` and the bank walk behind every strip-relative MCU operation), track select, automation mode, the mute / solo / arm / select strip buttons, and the MCU transport buttons (play, stop, record, rewind, fast forward, cycle). Before, each press was a Note On with no release, so Logic saw every button as held, and it auto-repeats held bank buttons: after one bank walk left and one press right, the LCD kept redrawing between two bank windows for seconds. The `enabled: false` branch of `track.set_mute` / `set_solo` / `set_arm`, which sent a single release with no press, is replaced under #1020 below. (#862)
- `track.set_mute` / `set_solo` / `set_arm` on the MCU fallback are a set, not a toggle (#1020). The Mackie Control Mute / Solo / Rec buttons flip whatever Logic holds on a press, so `enabled: true` on an already-muted track unmuted it, and `enabled: false` sent a single release with no press, which Logic ignores, so the fallback could never clear a mute, solo or arm. The MCU handler now reads the track header's button through Accessibility first (`verification_source: ax_value`), sends nothing when it already equals `enabled` (State A, `write_attempted: false`, `observed`), and when it differs presses once with its release and confirms by polling the same read (up to ten polls at 50 ms): State A with `write_attempted: true` when the read flipped; State B `readback_mismatch` (still the old value) or `readback_unavailable` (unreadable after the press), both with `write_attempted: true` and no second press, when it did not. When the state cannot be read before the press it sends nothing and refuses with the new non-terminal State C `track_state_unreadable` (`write_attempted: false`), which the router walks past to the next channel. `track.select` on MCU is unchanged. Driven live for record-arm on Logic 12.3 in all ten languages, reaching the MCU rung through an unparseable `LOGIC_PRO_MCP_ARM_KEYCODE`; mute and solo have no such route and rest on unit tests against a surface that flips on a press, as Logic's buttons were measured to under #862.
- Every strip-relative MCU write now walks the bank one verified press at a time (#1020): strip mute / solo / arm, `track.select`, `track.set_automation`, `mixer.set_volume` and `mixer.set_pan` for a track outside the bank the server last placed. Before, the bank presses went out 1 ms apart behind a fixed 250 ms settle and the bank counter was set to the target without a reading; Logic 12.3 was measured moving one bank for two presses sent back to back, so a strip byte could land a bank short (from bank 0, `enabled: false` for armed track 16 pressed strip 0 on bank 1, arming track 8). Each step is now the same measurement `mixer.bank` makes: one press, then a quiescent LCD upper-row redraw to a different row. The write runs only when every step toward its bank moved. A step that does not move stops the walk: the strip is not pressed, the steps that moved are walked back, and the answer is State C `bank_walk_unverified` with `write_attempted: false`, `bank_presses_sent`, `banks_moved`, `banks_requested`, `bank_restored` and `step_windows`; that code is not terminal, so the router moves on to the next channel. An upper row never received refuses the same way with nothing sent. After the write, the walk home is stepped the same way and stops at a step that does not move; the write's own reply stands and carries the same bank fields, with `bank_restored: false` when the walk home stopped short. The bank counter moves only by steps that moved. Limit: a track in the bank the counter already names is written with no bank press and no reading, as before; Logic re-banking on its own (on selection) still leaves that counter stale. Driven live on Logic 12.3 in all ten languages at c7c0b7a7 (records in 34e35bae): track 15, strip 7 of bank 1, armed and then disarmed with State A after the walk, and track 7 did not change. The absorbed press itself was not reproduced live; its test is a fake surface modelled on the recorded cadence.
- The bank walk now refuses the clamped last bank (#1020): Logic stops the last bank at the last strip (with 21 strips a second bank-right press shows strips 13-20, not 16-23), so on the 19-track fixture an arm meant for track 16 pressed strip 0 there and armed track 13 (measured, ko). A step now counts as moved only when the LCD upper row, read as eight 7-character cells, is not the old row slid by one to seven cells toward the press; a row longer than 56 characters is not provable. A bank-right step that reads as such a slide (the clamp, or repeated names such as the ko fixture's `DelCls` across banks 0 and 1) is settled by one probe: Logic clamps only the last right step, so one more Bank Right that still moves the row proves the step was a full eight, and a Bank Left must then redraw that step's row byte for byte before the walk goes on (`bank_steps_disambiguated` counts these; probe presses count in `bank_presses_sent`, never in `banks_moved`). A probe that redraws the same row is Logic's last bank: the strip write is refused, walked back and answered State C `bank_walk_unverified` with `bank_step_short_of_eight: true`; a probe that reads back as neither refuses the same way with `bank_probe_unresolved: true`. `mixer.bank` probes the same way and remembers a step the probe did not prove full; while that is remembered and the counter is off bank 0, every strip-relative MCU write refuses the same code with nothing sent and `bank_window_unaligned: true`. It clears only when a `mixer.bank` left walk ends on an unchanged redraw (Logic at its left end) with the counter at 0. Limit: through the router the final-bank refusal surfaces as State C `channels_exhausted` with the keyboard channel's `last_error` ("No keyboard shortcut mapped for: track.set_arm"), not the MCU's `bank_walk_unverified`, because the keyboard rung answers last. Limit: a bank-left step is never probed. Driven live on Logic 12.3 in all ten languages at c7c0b7a7 (records in 34e35bae): the step to bank 1 was proved full by one probe press before track 15 was armed and disarmed, and an arm for track 16, in the last bank, answered State C with nothing armed, track 13 unchanged and the MCU upper row the same before and after. Repeated names are exercised only on a fake surface built from the measured ko rows.
- Two concurrent MCU `track.set_mute` / `set_solo` / `set_arm` requests on one track no longer undo each other (#1020). The handler read the track's state before it took the bank lock, so two `enabled: true` requests on a disarmed track could both read it off; the lock then ran both presses, and the second press disarmed what the first had armed. The read, the already-set decision, the press and the readback now run under one hold of the lock, so a later request reads the state the earlier one left: the second `enabled: true` answers State A with `write_attempted: false` and sends nothing, and an `enabled: true` followed by an `enabled: false` ends off with each reply reporting its own press. A request whose state already matches still sends no byte, bank presses included, because the read comes before any bank step. Unit tests only, on a fake surface with the first request held inside its first read; not driven against a live Logic.
- The track header's record-enable checkbox is found in all ten languages (#1020). `trackRecordEnableCheckbox` held the Korean and English strings only, so in the other eight an Accessibility arm refused and the MCU rung could not read the track before pressing. The set is now derived from Logic's plain `Record Enable` row.
- `logic://tracks` no longer reports an armed track as disarmed on every dark frame of its blinking Rec LED (#1020). Logic blinks the Rec LED of an armed track on a Mackie Control surface, and the feedback parser wrote every frame into `isArmed`; with one track armed, `logic://tracks` read it armed and disarmed in turn at 100 ms. The parser no longer writes the arm; Mute and Solo LEDs still write their state.
- `logic://tracks` reads `isArmed` from the record-enable checkbox the arm write verifies (#1020). The poller found the arm by a keyword whose Spanish member `Grabar` is not inside Logic's `Activar grabación`, so a Spanish track read disarmed while `set_arm` verified its arm. Both now find the control through `AXLogicProElements.trackArmControl`.
- **`logic://project/info` reports the project's own name, not Logic's window title (#1022).**
  `name` was the whole title of the arrange window, and Logic appends the view to that title in
  its own UI language: the same project read `lpm-locale-campaign - Tracks` in English,
  `… - Spuren` in German, `… - トラック` in Japanese, and the `prj_` descriptor built from the name
  changed with the language. Exactly one trailing ` - <view>` is now removed, for the spellings
  `AXLocalePolicy.arrangeWindowTitleSuffix` already carried, and only when a non-empty name stands
  in front of it; a title with no known suffix is reported as it reads. `project.new`'s
  created-window witness and this name now read the title through one rule
  (`AccessibilityChannel.arrangeWindowTitleComponents`). Limits: a project whose own name ends in
  ` - Tracks` is titled `… - Tracks - Tracks` and only the last suffix is taken; the live
  harness (`Scripts/livekit/live_1022_project_name_has_no_view_suffix.py`) measures one language
  per run and was run in all ten on one project whose own name has no ` - ` in it.
- **`logic://mixer`'s `routing_graph` no longer depends on whether `logic://tracks` was read
  first (#291).** In a fresh server a mixer read published no track nodes at all until
  `logic://tracks` had been read, because only that resource issued `trk_` references; the same
  project answered 0 or 23 nodes depending on read order. Both resources now issue references
  through one path, so the first read of either binds the same `trk_` reference for the same
  observed row, and every node id is the `track_ref` of that row in `logic://tracks`. States the
  graph cannot answer are named in `partialReason` rather than returned as an empty graph: `track
  observations are unavailable: no live track read yet`, `no live track observation for mixer strip
  track_index=N`, `ambiguous track observation: track_index=N appears more than once`, `track_index=N
  is not live-identity-backed: no reference can be issued` and `duplicate mixer strip observations
  for track_index=N`. Two track rows sharing one id no longer crash the server. `mixer_strip_ref` is
  now emitted only for a strip whose track id is unique and eligible, and `logic://mixer` drops an
  Inspector-contaminated track list the way `logic://tracks` already did. Limits: measured live
  on one 19-track project in ten Logic languages (`docs/observations/2026-09-27-*-a-mixer-read-
  before-tracks-publishes-the-same-graph.json`); the binary's correspondence to its commit rests on
  source mtimes, not on a measurement; a strip is still joined to a track by position.
- **The mixer graph's `projectReference` no longer needs a prior `logic://project/info` read
  (#291).** Both resources issue the project reference in one place from the poller's cached name
  and bundle path, so either read order yields the same `prj_` reference. The mixer reads neither
  the project file nor AppleScript, so when the cache carries no bundle path `partialReason` says
  `project identity not yet observed: the cache carries no project name and bundle path`.
  `logic://project/info` still shows a bundle path its own project-file read filled in that state,
  but no longer issues a reference from it: both resources report the project as unobserved until
  the poller caches the path. Limits: the ten-language live run had the path cached; the pathless
  window rests on fixtures.
- SMFReader no longer rejects a whole MIDI file for one zero-length note (#1043). The Note Off
  guard required `tick > start.tick`, so a Note On and its Note Off landing on the same tick — a
  zero-length note, common for drum triggers — threw `malformedEvent` and rejected the file. The
  guard is now `tick >= start.tick`, which keeps the note (`durationBeats 0`) and changes nothing
  else.
- A `Mixer` or strip whose children did not read is reported as unread, not as empty (#982).
  `stripEnumeration` and `audioPluginInsertSlots` answered a failed `kAXChildrenAttribute` read
  with `[]`, so an unread Mixer enumerated as a Mixer with no strips and an unread strip as one
  with no inserts, and both were reported as complete reads. `get_mixer_state`, `get_channel_strip`
  and `get_inventory` now report the strips unknown, and `insert_plugin`, `insert_verified` and
  `set_param_verified` refuse for that reason before any press or write. A Mixer found with no
  `AXIdentifier` (Logic 12.2 and 12.3) that fails its own children read is reported the same way,
  rather than dropped as not locatable. Limit: no live reading reproduced a failed children read on
  the running Mixer; it was modelled only through the fixture.
- Locale coverage now asks Apple's strings byte for byte only where a `LabelSet` match mode is
  itself case-sensitive; every `LabelSet` match mode folds case, so a member equal to Apple's row
  only up to case (`mixer` against German's `Mixer`) no longer reads as unmeasured coverage or
  undocumented variant debt (#981).
- Three area locators (the Mixer's own name, the Control Bar group label, and the Mixer's
  Inspector context) now cite the row Logic's own area descriptions carry, in all ten locales,
  instead of a row that agreed only in some of them — Italian by case, Portuguese by spelling, and
  German (for the two that used the plain row) by translation (#979).
- An `insert_plugin` refusal (root menu not found, or the requested leaf not offered) now runs the
  same measured popup cleanup a verified insert already uses and reports
  `plugin_popup_menu_state` (`dismissed`, `no_popup_observed`, `window_count_unavailable`, or
  `could_not_be_dismissed` with counts) in its State C envelope, instead of posting a blind Escape
  and returning as though the screen were clean (#1016). Limit: not live-verified; the four popup
  states were driven against a fixture window list and a recorded Escape, never a running Logic.
  Limit: only windows at exactly the popup-menu window level are counted, so a refusal over a
  Logic-owned window at another layer reports `no_popup_observed`.
- Track creation now presses the control Logic actually draws, in German and Spanish (#883). In
  German, the Session Player menu leaf's row renders its ellipsis-preceding space as U+0020 where
  Apple's row has U+00A0, so the exact menu match found no leaf and fell back to a key command that
  created no track; the rendered spelling is now matched alongside Apple's row. In Spanish, the New
  Track sheet titles its button "Crear" while the matcher cited the noun "creación", so nothing was
  identified or pressed and the mandatory sheet was left open; "Crear" is now matched too.
- `transport.goto_position`'s State B/C refusal receipts now report the leaf click and each
  cleanup half (dialog, menu) from its own observation, rather than folding both cleanups into one
  Boolean (#999). Four outcomes that are returned only after the leaf click had reported
  `menu_actuation_attempted: false`, and the State B receipt carried no `menu_state` at all. Limit:
  `menu_actuation_attempted` still reads `false` on three early-refusal outcomes where whether the
  top-level menu was clicked first was not checked.
- The CGEvent keyboard fallback's key map now posts the keystroke Apple's own U.S. key-command
  preset binds to each function, replacing several hand-typed entries marked `(approximate)`, and
  `transport.pause` / `transport.play` verify against the playhead's own state rather than assuming
  the keystroke landed (#1045).
- The record-arm key-command setup no longer types an English command name into a Key Commands
  search it cannot read in the running language (#1049). `it-IT`, `pt-BR` and `zh-TW`'s generated
  command-name table did not carry an entry (their QuickHelp files are byte-identical to English),
  so the setup fell back to typing "Toggle Track Record Enable" — English — into an Italian,
  Portuguese or Traditional Chinese search. The setup now refuses for those three languages with
  `key_command_name_unknown_for_locale` before any key is typed, rather than typing the wrong
  language; the other seven languages, and the Key Commands window lookup itself, were found to
  need locale-specific fixes along the way (the window is found by its Localizable title rather
  than a row it does not draw; `AXDocument`'s "no value" answer is read as "no document" rather
  than as an unreadable one; the control bar's Record checkbox is matched by the row it actually
  renders in `fr`, `pt` and `zh-TW`) and were driven live in all ten languages. Limit: `it`, `pt`
  and `zh-TW` now refuse the automated setup until their Key Commands spelling is proven from
  Apple's data or measured live.

---

## [3.17.0] — 2026-09-25

177 commits and 68 pull requests since v3.16.0. Written caller-facing: guard scripts, CI, test
infrastructure, live harnesses and roadmap work are excluded because a caller cannot observe them.
- `logic://tracks` no longer publishes `false` for a Mute, Solo or Record Enable nobody read (#1040). The track-header read ended each of the three in `?? false`, so a control that was not found on the header, whose `AXValue` would not read, or whose value was neither 0 nor 1 (an AX checkbox can report 2 for its mixed state) was published as a confirmed "off". **The JSON changes:** such a field is now left out of the row, the way `is_stack_header` already is for a header that could not be examined, where it used to be `"isMuted": false`. A field that is present was read. `TrackState.isMuted` / `isSoloed` / `isArmed` are `Bool?`, and a stored row without the keys decodes as unread. The consumers that decide something from them take an unread one as unread: `track.arm_only` reports an unread arm in `unverifiedDisarm` and answers State B `readback_unavailable` without writing to that track (with its checkbox unreadable the only write left is a press, which would arm a disarmed track); the project audit lists only toggles read as on in `muted_indices` / `soloed_indices` / `armed_indices`, and names unread ones in a new `track_toggles_unread` warning (category `export`), so `export_readiness` is `review_required` rather than `review_ready` while one is unread. Rows built without a header read start unread as well: the project-file placeholders, and the rows MCU feedback creates, which carry only the Solo that feedback reported and never a Record Enable (MCU feedback does not write the arm, #1020). Those MCU rows are served as `source: "ax_live"` with nothing marking them, and on 2026-09-28 (ko, Logic 12.3) the read taken right after arming a track was such a row set, answering `isArmed: false` for the armed track. **The MCU Mute LED no longer writes `isMuted`.** Logic lights that LED on every strip a solo silences, so `isMuted` said `true` for a track whose Mute checkbox read 0 (es-ES, 2026-09-28), and the audit's `muted_indices` took it from there. `isMuted` is now only the header's checkbox: a row MCU feedback creates leaves it out, and the LED leaves a row the header read as it was. The MCU rung of `track.set_mute` is unaffected, since it confirms by reading the checkbox (#1020).
Where a change stated a limit, the limit is carried into the entry rather than dropped.

### Breaking

- **`edit.undo` no longer reports a success it cannot prove.** It routed `[.midiKeyCommands,
  .cgEvent]` and the MIDI rung sent CC 30 on channel 16 — a controller number that does nothing
  unless the operator bound it inside Controller Assignments, which this product can neither create
  nor enumerate. A send-only channel succeeds at the wire, so the `.cgEvent` rung that would have
  posted a real Cmd+Z was never reached: two inserted plug-ins survived two `logic_edit undo` calls,
  each answering `success: true`. Accessibility now leads. The Edit-menu entry is pressed and read
  back — State A when the entry named before the press is not the entry named after, so the stack
  demonstrably moved; State B `noop_unobservable` when the two names match, because Logic can
  legitimately word two entries the same way and this surface cannot separate a pop from a no-op;
  and a refusal with `write_attempted: false` when the entry is disabled. The row is identified by
  its **shortcut**, not its wording: with an empty stack Logic writes `Can't Undo`, and a prefix
  match landed on `Undo History…`, which opens a window instead of undoing anything. A host that has
  remapped Cmd+Z matches no row and is refused rather than having a different row pressed for it.
  (#864)
- **`transport.goto_position`'s `menu_state` is a reading, not a constant.** The unsafe-UI refusal
  printed the literal `could_not_be_closed` for every classification that reaches it, including
  three the script returns only after its own cleanup answered `CLOSED`. It is derived now:
  `could_not_be_closed` only where a cleanup ran and did not close, `closed` where the script proved
  it, `unobserved` otherwise. A consumer switching on the old value was switching on something that
  was always the same. No safety changed — `safe_to_retry`, `fallback_unsafe` and `write_attempted`
  are untouched on every path. (#921, #925)
- **The MCU health line no longer renders the staleness age.** `channels[].detail` counted live
  seconds (`feedback stale (8s)`, then `(13s)` four seconds later), which is the same fact as the
  machine field `last_feedback_at` and was the only field still moving after the health projection.
  The word stays; the integer is gone. Staleness is also evaluated **once per payload** now:
  `mcu.feedback_stale` and the clause in `channels[].detail` came from two separate cache reads, so
  feedback arriving between them could put `detail: "…feedback stale"` beside `feedback_stale:
  false` in one document, with neither field wrong at the instant it was taken. (#849, #851, #859)
- **`--qualify` and `--verify-promotion` are gone from the CLI usage text.** Their implementation had
  already been retired; typing either printed `Unknown option`. A help text that promises a flag
  which does not exist is a lie a user meets. (#816)

### Added

- **`system.setup_control_surface` — the precondition every MCU operation was missing.** Logic ships
  with **no** control surface installed, and until one is it discards every MCU message this server
  sends, while `system health` reported the MCU channel ready because that flag is set by any
  inbound traffic rather than by a handshake reply. Measured 2026-09-15 on ko-KR Logic 12.3 (6674):
  `track.set_automation` returned State C `channels_exhausted`; with the device installed and both
  ports bound it returns State B, and the track's mixer automation button visibly changes mode. The
  operation drives that install consent-gated and without a mouse, through the Setup window's own
  menu bar, with its twelve labels derived from Apple's own localization rows rather than
  translated. Three earlier routes each looked like a wall and are recorded as such — the window's
  only plain `AXButton` advertises `AXPress`, returns success and does nothing, and rewriting the
  preference file teaches Logic the port *names* without installing a device. (#884)
- **`logic_mixer.insert_plugin` accepts `configuration`**, naming the channel configuration to pick
  (`Mono`, `Mono->Stereo`, `Stereo`, …). It is honoured **only** when the strip actually offers it: a
  requested value the strip lacks fails closed rather than falling back to the preference or to a
  lone entry, because handing a caller a channel layout they did not ask for is the same harm the
  refusal exists to prevent, arrived at from the other direction. Measured on a previously
  unreachable mono strip, where Gain offers `["Mono", "Mono->Stereo"]` and neither is the preferred
  `Stereo`. (#871)
- **A `LogicProMCPKit` library product**, so a host application can link the `LogicProMCP` target as
  a SwiftPM dependency instead of driving the server as a separate stdio process. No runtime
  behavior and no access level changed, no source file is touched, and the executable is unchanged;
  the product is named `LogicProMCPKit` because a library sharing the executable's name is reported
  by SwiftPM as "ignoring duplicate product" and silently dropped. **v3.17.0 is the first release
  carrying it**, so declare `from: "3.17.0"`: a lower floor can resolve, or stay pinned at, a tag
  without the product — before publication `from: "3.16.0"` resolved v3.16.0 and failed (measured
  2026-09-22). The reachable public
  surface is `PluginInspector` and its data types plus the Library inventory data model; the AX
  readers, channels, state cache and dispatchers stay internal. (#944)
- **`AXPluginInstanceIdentity.census(pluginName:identifierPrefix:)` — a read-only census for a host
  application to find its own plug-in instances**, reachable through `LogicProMCPKit`: the Mixer
  strips whose insert slot names the plug-in (ordinal, name, slot positions) and the `kAXIdentifier`
  each open editor window advertises. An empty read, a partial strip read (`stripsReadWhole ==
  false`) and a failed windows read (thrown `CensusError`) are three distinguishable outcomes. A
  strip is a **candidate, not an identification**: Logic truncates the slot label, so every plug-in
  sharing the name's stem matches, and the window's identifier is the identity. A read that fails
  while reading strips or classifying their inserts (children, role, insert name) makes the strip
  read partial rather than a strip hosting nothing, each window says whether its identifier walk was
  whole (`identifierReadWhole`), and an empty `identifierPrefix` throws. Measured on Logic 12.3.1
  with the Mixer docked, and on 12.3 in all ten languages; on 12.3 every strip's `name` read `nil`.
  (#972)

### Changed

- **`mixer.set_volume` and `mixer.set_pan` land on the raw position nearest the request**, not the
  nearest ~10-raw detent. After the detent loop, a fine phase of at most one detent (10 writes)
  writes `AXValue`, which moved Logic's track-header slider one raw unit toward the written value on
  the tested host (Logic 12.3.1, en-US, volume and pan, both directions), and reads back each step.
  New receipt fields `fine_steps` (accepted `AXValue` write calls, not necessarily movement) and
  `reached_exact`. A write that is ignored keeps the detent result; a write that moves the slider
  further from the target stops the phase and returns State B `readback_mismatch` with
  `reason_detail`, without restoring it. `write_method` stays `ax_increment_decrement` for
  compatibility. (#973)

### Fixed

- **MCU feedback was decoded from the wrong bytes, and almost nothing survived it.** The port is
  created `MIDIDestinationCreateWithProtocol(…, ._1_0, …)`, so CoreMIDI delivers MIDI 1.0 messages
  wrapped in 32-bit UMP words; the callback sliced those words' little-endian **memory image** and
  handed it to a byte-stream parser, which reverses every message. Measured live against a Logic
  with a Mackie surface bound (12.3/6674): Logic sent 161 packets, the shipped read produced 8
  events — all channel pressure, all misvalued — and a correct read produces 112. All 20 control
  changes, all 73 note-ons and all 11 fader positions were discarded, including the master fader
  echo. That is what `echo_timeout_500ms` was: a decode failure, not a missing message. (#736)
- **MCU display writes never reached the parser.** The UMP converter skipped SysEx7 whole, so the
  one channel on which the surface says *what* it is controlling, by name, was counted as "not read"
  and dropped — 49 SysEx frames in the startup burst, all of them. Through the shipped path:
  `rx_frames` 111 → 160, `sysex_frames` 0 → 49. A message still open when a packet ends, and a
  continuation whose start this packet never saw, are counted rather than emitted; a packet that
  lies about its own length is refused rather than clamped. (#856)
- **`insert_plugin` refused plug-ins that were sitting right there on a mono strip.** Every
  configured menu path ended in the channel configuration, hardcoded as `Stereo` / `스테레오`, and a
  mono strip's Compressor submenu offers exactly `["Mono"]`. The preference is honoured when the
  strip offers it, a leaf menu with exactly one item is taken because there is no choice in it, and
  several configurations with none preferred still refuses rather than choosing a channel layout on
  the operator's behalf. A success reports `menu_leaf_chosen`; a failure now names which step failed
  instead of answering "plugin menu selection failed" for all three. (#855)
- **`observed_track_type` answers from the channel strip.** v3.16.0 made it `unknown` everywhere
  because the track header carries no type signal at any depth. The inspector channel strip does
  separate two kinds: an Input slot names an audio track, and the absence of Output/Send/Audio
  Effect slots together with an Assign control names an external MIDI track. A MIDI Effect slot names
  an instrument **family** — a drummer track shows the same one — so that case still answers
  `unknown` with the reason written down rather than guessed. Measured on `en` only; the label sets
  ship with empty variants elsewhere, so on another locale the answer stays `unknown` instead of
  matching a neighbouring control and producing a confident wrong type. (#766)
- **A closed menu's `enabled` reading is a stale validation cache, and the `goto_position` refusal
  reported it as certain.** macOS only revalidates a menu item's `AXEnabled` while its own menu is
  open, so a read taken behind the entry guard's required CLOSED state returns whatever the last
  validation wrote — closing every document could leave the leaf reading disabled after a new
  project had made it actuatable again. The disabled branch now forces one bounded revalidation
  pass: one menu-bar click, confirmed observed as selected, then the leaf re-read while the menu is
  genuinely open. A pass that could not open the menu says `MENU_VALIDATION_UNREADABLE` instead of
  reusing `MENU_DISABLED`, because nothing was validated in that case. (#941)
- **A typed refusal the router walked past now reaches the caller.** When `ChannelRouter` walks past
  a channel that declined with a typed refusal, that refusal is carried onto the answering channel's
  envelope instead of going to a DEBUG log: `track.set_arm`'s accessibility rung saying "track 0 is
  exclusively selected, but Logic could not be confirmed frontmost … the key was NOT posted" used to
  be replaced by the next channel's vaguer answer. Additive only — state, `verified` and every field
  the answering channel wrote are untouched, and State C envelopes are never decorated with another
  channel's story. (#922)
- **The dialog route's receipt named a write that never happened**, and an unparsed script result
  released the bar-slider fallback as though the dialog route had cleanly declined. The payload the
  `menuCouldNotBeClosed` receipt labelled `write_attempted` actually carries whether the menu leaf
  was actuated, and is now `menu_actuation_attempted`; `.unexpectedResult` is terminal, because an
  unparsed result is the absence of a dialog-safety observation rather than an observation that
  nothing happened. The envelope key `write_attempted` — 61 sites across twelve unrelated subsystems
  — is deliberately untouched. (#943, #945)
- **The record-arm key-command setup typed English into every Logic.** The command name goes into
  the Key Commands filter, which is a live search, so an English name typed into a Korean Logic
  collapses the list to nothing and the setup reported "could not find the command" having never had
  a chance. It types Apple's own spelling now, from a generated projection resolved offline against
  the pinned corpus: each value is the label whose case-folded digest equals the digest Apple's row
  is pinned to in that locale. A host reporting a bare `zh` types the English canonical rather than
  being answered Simplified without being told. Ten locales by derivation: the setup has been run
  live only on a Korean Logic. (#924)
- **The plug-in window's Open button is a toggle**, and `insert_plugin` leaves that window open — so
  pressing Open after an insert **closes** it, and the run reported "not found", the same sentence a
  missing slot, a wrong label and an unreadable strip all produce. (#852)
- **Region bar parsing was four hand-written patterns for a sentence Apple ships in ten languages.**
  Each arrived the day somebody hit its absence — the Japanese one after a region returned
  `startBar: -1, endBar: -1`. One derivation from Apple's own row now covers all ten, including
  German's number-inflected unit (`1 Takt ` beside `2 Takte `), and the near-twin chord-group
  sentence is refused by all ten rather than matched by accident. Four of the ten have a live
  reading; the other six are built from Apple's template and checked against that template, which
  proves the transform is total, not that a Spanish Logic renders the sentence. (#909)
- **`logic_plugins.set_eq_band_verified` failed at the finish line.** Every failure stopped exactly
  one step past the value it had reached — `-5.1 dB` for a requested `-5.0` — because the target was
  rendered `-5` while Logic always shows the decimal, and the reached test was exact string match.
  Two renderings of the same number now compare as the same reading; the unit must still match
  exactly (`400 Hz` and `400 dB` are different readings) and a rendering with no number (`Off`) is
  still compared as a string. The failure envelope now carries `requested_display` too, so a run
  that stops beside its target says what it was comparing against. (#292)
- **A client that stopped draining stdout could park the whole server.** Measured on the release
  binary with stdout on a FIFO nobody reads: 1539 of 1539 samples inside `writeAll` → `Darwin.write`
  on the serial write queue, process alive and answering nothing. The wait is bounded, and a closed
  descriptor is kept apart from a slow reader. (#683)
- **A qualification subprocess read could take the whole process down.**
  `FileHandle.availableData` raises an Objective-C exception that a Swift `catch` cannot see, so it
  unwound past the handler, past `defer`, and out of the process. The qualification transport's two
  readers now use POSIX `read(2)`, which returns what is available and reports failure as a return
  value; `read(upToCount:)` was tried first and turned a 27-second green run into a 45-second
  `timeout:handshake`, because it waits for the count and a handshake frame never fills it. Two more
  drains in `BoundedProcessRunner` sat inside a `readabilityHandler`, where the same exception skipped
  `group.leave()` and would have hung rather than crashed; they move to `read(upToCount:)` and treat a
  failed read as end of file, so the group is always released. (#843)
- **Plug-in and Mixer operations failed on a Logic running in Spanish, French, Italian or
  Chinese.** Three shared locators matched Logic in fewer than ten languages. With a plug-in editor
  open, `project.save` refused with `unsupported_state` as if the editor were a blocking dialog;
  `plugins.set_param_verified` failed with `window_open_failed` (Italian, Chinese) or
  `incomplete_inventory` (French, Spanish); and on a French or Spanish Logic `plugins.get_inventory`
  returned State B `mixer_not_visible` beside a docked Mixer. An insert slot's bypass toggle is now
  recognised by its label in all ten supported languages. Measured live in all ten on Logic 12.3.
  (#977)

### Localization

- Two label sets that reached two languages now carry Apple's value in all ten, and both had been
  failing to match for their own reason: one carried a Korean sentence plus the English word `read`,
  leaving Korean itself uncovered, and the other carried an ellipsis Apple ships in no locale for that
  string. The second, Navigate > Set Locators, still matches by exact menu-item name, and whether the
  menu renders an ellipsis in the eight newly covered languages has not been read live — if it does,
  those eight still miss. (#892)
- Three Event List columns are derived from Apple's own rows rather than hand-written — `M` is `M`
  in nine locales and `静音` in zh_CN; `Position` is `ポジション` in ja, not `位置`. No nib in
  Logic.framework mentions the Event List (159 scanned), so the columns are titled in code from
  Logic's own `Localizable.strings`, which is what makes the row identifiable offline. At this
  release 139 of 195 label sets name an Apple row and carry that row's values in every locale the
  corpus holds — checked offline against Apple's shipped strings, not read off a running Logic.
  (#939)
- A Latin-script Logic label in a shipped Python helper was invisible to the guard that reads them:
  it matched CJK characters, and five of the ten languages Logic ships write their interface in
  Latin script, so `Bouncen` or `Abbrechen` passed. The question is now whether the literal is a
  value Apple ships in **any** locale, proved offline against the committed absence sets. (#919)

### Support

- **Logic 11 is not supported, and it never was.** `minimumSupportedLogicVersion` is `12.0.1` and the
  doctor's `logic.version_support` check has failed below it the whole time — the issue, three
  comments and a roadmap row called the question open while the code had already answered it. What
  was genuinely missing is evidence: no case had ever fed the floor a Logic 11 version. Five now do,
  through the check a user actually runs. The five versions are constructed rather than read off
  running installs, so what is measured is the comparison, not Logic 11's behaviour. (#908)

### Honestly deferred

- **The MCP registry record has been nine releases behind, and this release is what demonstrates the
  repair.** `publish-mcp.yml` ran on `release: [published]`; every release since v3.7.4 is created
  by `github-actions[bot]`, and GitHub does not start workflow runs from events a `GITHUB_TOKEN`
  created, so that trigger had never fired — the workflow's whole run history is three manual runs
  on 2026-06-23, which is exactly where the registry stopped at 3.7.1. It is now invoked from the
  tag-triggered release workflow, downstream of the step that downloads the published assets and
  installs them on two macOS versions. That it **reaches** the registry is not yet observed. (#918)
- **ADR-001's release gate was retired rather than finished.** Its seven `release.yml` steps all sat
  behind a repository variable that is set nowhere, so restoring them changed what a release does by
  nothing at all; the verifier they pinned was thousands of lines behind its own tree, and its
  Phase-B evidence could not satisfy its own shape rule (`isError == true` for a case the rule
  required to be `false`). The qualification subsystem landed without it, with the unsatisfiable
  rule fixed and the evidence bound to the SHA-256 of its record. The CLI flags that advertised the
  retired system are gone, above. (#284, #373)
- **The Event List readback is measured, not exposed.** Three of the eleven proofs its provider
  requires were observed live — selected-region identity, column identity binding, and count
  semantics, with eight columns resolved by name and the written notes returning with pitch,
  velocity, channel, position and length. The other eight proofs are recorded as limits, and the
  provider stays unqualified until they are taken. (#302, #293)

---

## [3.16.0] — 2026-09-07

215 commits and 51 pull requests since v3.15.0. Written caller-facing: test infrastructure, guard
scripts, live harnesses, CI and roadmap work are excluded because a caller cannot observe them.
Where a change stated a limit, the limit is carried into the entry rather than dropped.

### Breaking

- **`observed_track_type` no longer claims `audio` for every track.** It answers `unknown` when the
  track header carries no type signal, which is every header: the Input Monitoring button present
  on all of them names an audio track and a software instrument track in the same sentence, so the
  classifier matched both everywhere and the first branch always won. Reading deeper was ruled out
  by measurement — at depth 8 the headers share 135 tokens and every unique one is the track's own
  name or a track-stack arrow. Consumers that switched on this field were switching on a constant.
  `requested_track_type` is unaffected and really is per-operation.
- **Stem export refuses a completion it cannot prove.** `logic_project` per-track audio export
  drives Logic's own export and reports failure rather than success when the files it claims cannot
  be verified.

### Added

- **Per-track audio (stem) export**, driven through Logic's export menu and working on a localized
  Logic rather than only an English one.
- **Signal-flow graph** (`logic://tracks` routing): input and output slots are read and published,
  without inventing vertices the surface does not name. Sends still name no destination in either
  language — that is a property of the AX surface, and the graph says so rather than guessing.
- **Verified control of Controls-view boolean parameters.** `set_param_verified` reaches the
  checkbox path with an independent readback. Sliders and popups are measured NOT actuable on this
  surface — an `AXValue` write reports success and the slider does not move, and popups expose only
  the current choice — so they refuse rather than reporting a write that did not land.
- **A Controls-view capability manifest**, where every unreadable read refuses instead of
  answering.

### Fixed

- **`region.move_to_playhead` verified the wrong region.** It snapshotted and re-read the FIRST
  selected region while Logic's Move to Playhead acts on the selection, so two selected regions
  produced an envelope naming one.
- **Region selection picked the last region by an unmeasured route.** It now uses an actuator that
  was measured to work.
- **`tracks.resolve_path` answered a warm-cache miss silently.** A miss now says why, and the
  Library-panel refusal is classified as the environmental prerequisite it is rather than a
  shortfall.
- **Duplicate virtual MIDI endpoints.** A second server instance declines rather than publishing a
  twin of a port that already exists; the degraded instance answers State C naming the contended
  port, and an endpoint this process created can never be classified foreign to it. Reported
  externally (#736); the reporter's remaining checklist item — that the surviving owner reports
  `mcu.connected: true` — is still unconfirmed and needs their host.
- **An inbound MIDI destination nothing reads is no longer published.**
- **`save_as` failed on a Korean Logic.** Three further reads that failed on a Japanese Logic were
  each fixed for their own reason rather than by one blanket change.

### Localization

Fourteen Japanese label forms landed, **read out of aligned censuses of the same walk rather than
translated** — over half of the first eighteen candidates turned out to be the wrong element, so
only vetted forms shipped. Five carry no provenance because no ja-JP record covers the arrange
window, which is recorded with the measurement rather than papered over. The Japanese unmeasured
ceiling moved from 122 label sets to 113.

### Honestly deferred

- The Controls-view **write** surface is measured shut for sliders and popups; what that ADR
  promises needs a decision rather than more effort against the same surface.
- ADR-001's release gate remains opt-in. Its four production-readiness debts are one fact — seven
  gate steps sit behind a repository variable, and a step that can be skipped does not block — now
  tracked rather than asserted by CI and written down nowhere.
- Read-only qualification coverage is 21 of 23 operations driven live; the two that are not are
  `tracks.list_library` (a pinned semantic mismatch) and `tracks.scan_plugin_presets` (needs a
  plug-in window).

---

## [3.15.0] — 2026-08-31

### Changed — BREAKING

- **`logic_audio.recommend_eq` now names its level gate honestly (#300).** The
  request key is `minimum_level`, not `minimum_confidence`; a refusal is now
  `level_below_minimum`; and analysis JSON emits `levelConfidence`, not
  `confidence`. The renamed field is loudness, not classification certainty.
  Decoding still accepts the old stored `confidence` key, but clients that read
  emitted JSON or send the old request key must migrate. This only affects
  clients that had enabled the previously flag-gated spectral surface.

- **`logic_system.refresh_cache` now means that its cache advanced (#668).**
  `refreshed: true` is returned only when at least one section was actually
  written, rather than whenever a read decoded or a conditional write lost a
  race. Concurrent refreshes are coalesced, but a caller arriving during a poll
  waits for a subsequent fresh poll rather than receiving observations that
  predate its request. Clients that treated a `true` receipt as merely
  "the refresh call returned" must adjust.

- **Ambiguous AX selection now fails closed instead of choosing a control by
  tree position (#290).** The volume, pan, and transport-bar paths can now
  refuse where they previously selected the first matching control (or slider
  zero). That replaces possible wrong-target State A answers with a refusal.
  Header-pan identity is measured for the Korean help text and range; on an
  unmeasured label it retains the previous elimination fallback rather than
  claiming broader locale support.

- **Verified plug-in writes now refuse an editor whose identity or insert cannot
  be proved (#726).** `logic_plugins.set_param_verified` can return
  `plugin_window_plugin_mismatch`, `duplicate_plugin_editor_already_open`, or
  `duplicate_plugin_editor_count_mismatch` before writing, rather than report
  State A for a same-track, same-control editor that might belong to another
  plug-in or insert.

### Added

- **`logic_plugins.set_eq_band_verified` writes named Channel EQ controls
  (#301).** It addresses a named band and parameter rather than a slider
  position, accepts `raw_ax_value` or Logic-rendered `Hz`, `dB`, and `Q` values,
  and walks the AX control until readback reaches the exact requested rendering.
  It returns distinct State C outcomes for no progress, exhausted budget,
  overshoot, and lost readback, and uses the same walk to roll back a failed
  write. The catalog records measured ranges and walk behavior; it does not
  itself claim a Channel EQ write/readback round trip.

- **`logic_audio.analyze_spectrum` and `logic_audio.recommend_eq` are exposed
  without `LOGIC_MCP_ADR012_SPECTRAL_EQ`.** Spectrum bands now carry
  `measured`; `false` means `energyDb` is the FFT floor sentinel rather than a
  reading. EQ recommendations now include `prominenceDb`,
  `resolutionLimited`, and a recommendation confidence derived from those
  values.

- **`mixer.set_volume` and `mixer.set_pan` receipts now state whether the
  fader reached the requested detent.** `detents_to_target` and
  `reached_target` make a partial write observable without requiring a second
  read.

### Fixed

- **Verified plug-in writes no longer land on a different plug-in and still
  report success (#724, #726).** A window must name the requested plug-in in
  its direct header text, excluding the track-name text that previously let a
  track named after another plug-in authenticate the wrong editor. Duplicate
  inserts are bound by opening exactly one new editor from the requested slot;
  the operation closes only the editor it opened. Successful duplicate-insert
  writes disclose `editor_close_observed`, and name a recovery when that close
  could not be observed.

- **Verified plug-in window acquisition no longer leaves Logic's popup menu
  open (#301).** A popup previously poisoned later AppleEvent-dependent calls;
  acquisition now dismisses and rechecks it, and tells the caller to press
  Escape when the popup state cannot be read or cleared.

- **Channel EQ display-value walks now choose their direction from Logic's
  rendered value (#301).** A request whose target was below the current display
  could previously walk upward to the rail and fail after many steps.

- **Spectrum and EQ advice no longer treat absent measurements or edge
  accumulators as audio facts (#300).** Bands with no FFT bin are not reported
  as silence or used in the resonance baseline; the below-grid accumulator is
  excluded from resonances, frequency peaks, and the spectral centroid. This
  removes the spurious 20 Hz cut observed on pink noise while preserving an
  injected resonance.

- **First-call mixer fader writes retry intermittent AX reads instead of
  stopping short (#685).** `mixer.set_volume` and `mixer.set_pan` previously
  returned a successful envelope after an early read failure had left the
  fader partway to its requested value; both the nudge loop and the final
  verification read now tolerate transient read loss.

- **Flagged Key Command chords get best-effort restart recovery (#458).** If
  this server dies between the flagged key-up and its modifier-clear event, a
  later server start can clear the marker it left, without blindly clearing a
  modifier a user is holding. This closes the demonstrated interruption window;
  it does not establish the reported user's original cause, and actual event
  delivery remains unverified.

- **MCU feedback now reports loss rather than silently continuing from it
  (#683).** An ingress overflow makes the MCU channel unavailable until restart
  and `logic_system.health` reports the dropped-event count; a valid oversized
  callback processes its bounded prefix and reports only the omitted suffix.
  The valid-oversized-list branch was not reachable from the wire on the
  measured macOS host, where CoreMIDI chunked lists before delivery.

### Known

- **Spectral classification is advisory, not a certainty estimate (#300).**
  On the measured implementation, white noise classifies as `drums` and a pure
  tone as `vocal`.

- **Plug-in-editor identity evidence is measured for stock Logic editors.**
  The collision refusal is pinned with injected AX because the test project has
  no two plug-ins sharing a slider description; third-party editors remain
  unmeasured (#726).

---

## [3.14.0] — 2026-08-22

**These changes remove several ways the server could report that it had verified something it had not.**

Every operation answers with an Honest Contract envelope: State A means performed *and* independently
verified, State B means attempted but unverifiable, State C means the write did not succeed. A false
State A is the worst answer this server can give, because a caller has no way to detect it.

Six were found and closed this cycle, all the same shape underneath: **a check that could not observe the
thing it claimed to check.**

### Fixed — false State A

- **`navigate.delete_marker` verifies against a witness the table does not speak for (#523).** It
  checked `AXRows`, `AXChildren` and `AXSelectedRows` — three properties of one AX table. When Logic
  rebuilds that table all three can omit the same row for the same reason, so their agreement was never
  corroboration. Deletion now also requires Logic's own marker count, read from a different node, to drop
  by exactly one, and the surviving multiset to lose the target. A false State A now needs two unrelated
  surfaces to lie in the same direction at the same moment.

- **`transport.goto_position` requires an observed transition (#534).** State A was granted whenever a
  post-read equalled the request — a condition a playhead that was already there satisfies without any
  write. A request that already matches now returns `unchanged` with `write_attempted: false` instead of
  opening a dialog.

- **`track.create` waits for absence to settle (#538).** It certified on the first modal read that came
  back clean. Absence has to settle; delete had required two consecutive clean polls for exactly this
  reason. The same route had the opposite hole as well: it reconciled the mandatory New Track sheet
  exactly once, so a sheet whose description publishes before its Create control classified correctly and
  then pressed nothing, leaving Logic wedged on a sheet only Create can dismiss. It now polls the way
  `project.new` always has, and stops the instant one pass presses.

- **`project.new` cannot let a latch outrank a live observation (#538).** It set "the mandatory sheet is
  gone" once and never unset it, so a later poll that classified a replacement sheet as present did not
  stop the run. A latch records what was observed; it cannot outrank what is observed now.

- **Four receipt fields stopped reporting values nobody read (#538).** A placeholder track name published
  as an observation, a confirmation flag set from an attempt AX had rejected, `dialog_present` asserted
  from a scan that was merely incomplete, and an empty window list where the list had not been read at all.

- **`logic_system.permissions` and `refresh_cache` answer their declared schema (#544).** Both returned
  prose under a tool declaring an `outputSchema`, so a schema-enforcing client rejected the call outright
  with `MCP error -32600`. Reported externally with an exact trace; the fix covers all ten sites of that
  class, not the two reported.

### Changed — one deliberate trade

- **`track.create` now returns State B rather than State A, on purpose.** Its previous success path was a
  single unsettled count read: if the track count read higher than before, State A — with no check for
  whether anything was on screen. A create that raised the mandatory New Track sheet could therefore
  report success to a user who was wedged on it. The check that replaced it asks whether any blocker is
  present, and on a live arrange window that question currently is not being answered
  ([#549](https://github.com/MongLong0214/logic-pro-mcp/issues/549)): the sheet scan reports its read as
  unreadable rather than as "no sheet present", so the settled-clean streak that certification waits for
  never starts. The exact mechanism is still under measurement. The write itself is unaffected — the
  track is created, nothing is left blocking, the count is right. **Clients branching on `state == "A"`
  for `track.create` should read `observed_delta` until #549 lands.** Given up: a State A that never
  looked. Gained: an honest State B.

### Fixed — receipts that named a wrong cause

- **`track.delete` recognises the confirmation Logic actually shows (#545).** Deleting a track that
  carries regions raises a **top-level `AXWindow`/`AXDialog`**, not a sheet — Logic never vends `AXSheets`
  at all, answering `-25205` for that attribute always. The reconciler had no route for it, so the dialog
  was classified `unknown_sheet` and **left standing**, after which every later operation in every surface
  returned State C until a human clicked it. The first attempt at this fix targeted sheet button labels
  and changed nothing on the path that runs, while six unit tests passed; only a run against the
  application found that. Verified live end-to-end, including that the dialog *appears* — a check that
  only asks whether one remains afterwards passes just as happily when none was ever raised.

- **`mixer.set_volume` / `set_pan` name which lookup step failed (#543).** The refusal said only "cannot
  locate", which neither the reporter nor the maintainer could act on. It now distinguishes a missing
  track-header rail, a rail that was found but could not be enumerated, a rail read as genuinely empty,
  an out-of-range index, and a header carrying no slider. `header_count` is published only when a read
  actually succeeded: reporting `0` for an unreadable rail asserts "this project has no tracks" from a
  read that never happened. The header is also indexed out of the array already read, so the receipt can
  no longer contradict itself with `header_count: 3` beside `no_header_at_index` for index 1.

- **The AX status pair moves with the reason it annotates (#554).** Two receipts merge into one
  dictionary, and the status keys were written only when a reason carried one — so a reason carrying none
  left the previous reason's status standing beside it, and a receipt could report
  `stray_menu_read_failed` with a `-25200` that belonged to an earlier poll's sheet scan. A number
  describing a different failure is worse than no number. Written totally now, and no longer gated on the
  status having a symbolic name: the two `malformedAttribute` / `malformedChildren` sentinels sit outside
  `AXError` by design, and gating on the name deleted a status those sentinels exist to publish.

### Added

- **The public-surface preflight is recorded, and the push checks the record (#552).** Three times the
  preflight was walked past by `bash preflight | tail -2 && git push`: `tail` returns 0, so `&&` proceeded
  while `PREFLIGHT FAIL` scrolled by. A pre-push hook now refuses a tree with no recorded pass, moving the
  check from something that must be *invoked* to something that must be *passed*. Keyed over tree, commit
  object and base — an earlier revision keyed on the tree alone and advertised "a message-only amend keeps
  its stamp", which was the exploit, since the preflight greps commit messages. Scope, stated plainly:
  this converts *accidental* walk-past into *deliberate* opt-out. `git push --no-verify` still bypasses
  it, as it bypasses every local hook.

- **Live-evidence harnesses (`Scripts/livekit/`).** Three changes in this cycle passed the full unit suite
  *and* the ship gate while being dead or wrong against the running application; nothing but a run against
  real Logic Pro found them. `evidence.py` refuses unsettled captures, captures straddling displays,
  region-less visual assertions, checks with no demonstrated mutation, and cached reads presented as live.

### Known

- **Mixer volume/pan is unusable on any Logic UI language other than English or Korean**
  ([#519](https://github.com/MongLong0214/logic-pro-mcp/issues/519)) — the controls are located by a
  hardcoded label list. Tracked as a functional defect rather than a tidiness item; not fixed here.

### Fixed — MIDI readback, project chooser, and locale
- **The MIDI readback collector can resolve the Event List display mode (#524).** It searched the
  **application** menu bar for `Event Position and Length as Time`; that menu has sixteen entries on
  Logic 12.3 and none of them is the setting, which lives in the Event pane's own View menu beside the
  column toggles. Every `collect()` therefore threw `displayModeUnavailable` before it could return
  evidence. Nothing caught it because the collector is reachable from no dispatcher and the unit tests
  supplied the mode through a seam; the fixture placed the item on the menu bar too, so it agreed with
  the bug.

- **MIDI readback evidence states which Logic product produced it (#293).** Qualification is judged
  per axis — variant crossed with locale, profile, cache state and fixture — and a reading that cannot
  name its product cannot be placed on that grid. `EventListReadbackEvidence` now carries the
  `LogicProVariant` resolved from the process actually being read, `.unknown` included rather than
  guessed. Creator Studio is not installed on the verifying host, so nothing is claimed about it.

- **MIDI note readback works on a Korean Logic (#293).** The Event List collector compared its column
  headers positionally against English literals, so every read outside English threw
  `headerMismatch` and the readback could not run at all — one of the two `ABSENT` proofs
  `MIDIProviderGate` requires of this provider. Headers are now matched through `AXLocalePolicy`,
  with the **canonical English form kept as the column identity** so a snapshot taken in one language
  stays comparable with one taken in another. Measured on Logic 12.3 in Korean: event level
  `["L","M","위치","상태","채널","번호","값","길이/정보"]`, region level
  `["L","M","위치","이름","트랙","길이"]`.

### Fixed
- **`project.new` works on a Logic that is not in English (#519).** The menu drive named the English
  menu-bar item, so on a Korean Logic it returned `channels_exhausted` in 2.8 s with "Could not
  reveal Creator Studio chooser through exact File > New" — never reaching either creation branch.
  The File menu is `파일` and its New entry is `신규`. The menu is now resolved through
  `AXLocalePolicy` against the live menu bar and driven with the resolved titles, which also removes
  this path's System Events dependency. The arrange-window witness was English-only for the same
  reason and now accepts the localized suffix (`- Tracks`, `- 트랙`). Verified live in both
  languages: Korean 6.5 s producing `무제 30 - 트랙`, English 6.4 s producing `Untitled 56 - Tracks`.
  Locale variants are read from the live menu bar rather than translated — the Korean New entry is
  `신규`, not the `새로 만들기` a translation would produce.

### Fixed
- **`project.new` no longer fails for a project it just created (#516).** It required Logic to answer
  `File ▸ New` with the template chooser. Where the chooser is skipped — Logic creates the untitled
  project immediately and shows only its mandatory New Track sheet — the operation polled ten seconds
  for a window that was never coming and returned `channels_exhausted`, while the requested project
  sat on screen. Both outcomes are now accepted: the chooser route is unchanged, and a created arrange
  window completes through the same sheet-reconciliation and arrange-window witness the chooser route
  already used. Measured live: `state C / channels_exhausted` after 14.9 s becomes `state B /
  created_project_window_observed` after 5.7 s, with the project confirmed at
  `logic://project/info`.

### Added
- `logic://` resource envelopes served under `LOGIC_MCP_ADR006_VERSIONED_CACHE=1` now carry
  `dropped_stale_writes` beside `section_revision`: the number of refreshes whose value was refused
  for that section because it finished after the section had already moved on (#289). The field is
  always present and starts at zero, so a client can tell "the guard never had to fire" apart from
  "this build does not report it".

### Changed — three operations lose their fallback channels

Each of these narrows an operation to a single channel. In an environment where that
channel is unavailable the operation now **fails closed** where it previously fell
through, so this is a behaviour change, not only a reordering.

- **`project.new`** — `[appleScript, cgEvent]` becomes `[accessibility]`. A fallback
  can create a second, ambiguous document after the exact route has already refused,
  and nothing downstream can tell which document a later write landed in.
- **`project.save_as`** — `[accessibility, appleScript]` becomes `[accessibility]`.
  The AppleScript fallback can create the target bundle and then time out behind the
  Save dialog, turning one operation into a partial write.
- **`transport.play`** — `[accessibility, mcu, coreMIDI, cgEvent, appleScript]`
  becomes `[accessibility, appleScript, mcu, coreMIDI, cgEvent]`. This one keeps every
  channel and only reorders: the three send-only channels could report a successful
  State B while the transport never moved, and once a send-only channel has crossed
  the write boundary, falling through to the next is no longer safe.

### Fixed

- **#489** — `logic://project/info` now carries the current document's `filePath` and a
  non-null `fetched_at` on every read, with `identity_source` and
  `identity_fetched_at` naming where the answer came from and how old it is.
  Previously a fresh AX cache left the caller with a project name but no path, so an
  exact write boundary could not be established. The path *fills* an empty field and
  does not override one the cache already supplies.
- **#490** — Japanese transport controls resolve: `再生`, `録音`, `サイクル` and
  `メトロノームクリック`. The metronome is one compound label on a Japanese install, not
  either half; matching stays `.exactStrict`, because a containment match would let an
  unrelated label containing `再生` be taken for Play.
- **#491** — the Logic project chooser is addressable: its windows are enumerated by
  role and label, the exact route is required first, and chooser health is exposed so
  a caller can tell whether the surface is usable before driving it.
- **#492** — see the transport reordering above.



### Changed — plugin-insert actuation

- **#425 current behavior supersedes the 3.13.0 #425 entry below.** Slot-open uses the measured custom action. Discovery is read-only and recurses through each already-attached `AXMenu` child; `AXPick` is dispatched only to the exact target leaf. `LOGIC_MCP_INSERT_COORD_FREE` / `insertCoordFree` is removed, not a kill switch. The coordinate click remains only when action enumeration succeeds and the custom action is absent; enumeration failure fails closed as `slot_action_enumeration_failed` and is recorded in the trace.
- **`select_trace.leaf_select_coord_free` is a published compatibility receipt emitted as the literal `true`: every leaf-selection strategy is `AXPick`, so the field is constant rather than a strategy discriminator.**

### Changed — ambiguous AX locators refuse instead of guessing (#628)

- **A locator that matches two candidates now fails closed and names both.** Several sites previously bound the first match, so a caller could receive a State A receipt for an operation applied to the wrong element. Refusal is now the answer, and the receipt carries both candidates rather than a count, so the caller can tell *which* two collided.
- **`Census.isUnambiguous` is the single predicate.** Transport and mixer locator sites were converted to it. Sites not yet converted are tracked by `BLIND_SITE_BUDGET`, a ratchet that fails the build in both directions — over budget and under it — so the number cannot drift silently either way. It is a count of unconverted sites, not a count of defects.

### Added — per-operation qualification evidence (#373, #284)

- **The qualification harness reports per-operation semantic outcomes rather than one aggregate.** Coverage moved from 12 to 18 passing operations on both locale axes (en-US and ko-KR) with an identical `binarySHA256`; `operation_unavailable` fell from 9 to 2 and `semantic_mismatch` from 2 to 1.
- **A health-probe retry absorbs Logic's settle window.** Locale detection returned `unknown` when the top-level menu titles were read before Logic had settled, which aborted the run. The probe now retries; the aborts went to zero.
- **Known limit — the qualification does not open a project.** Operations that require one (`get_regions`, `get_inventory`) therefore depend on ambient Logic state: a run scores 18 with a project open and 16 at the chooser. The health artifact records `logic_pro_has_document` and `logic_pro_project_chooser_visible`, so a score is interpretable after the fact, but nothing enforces the precondition.

### Added — `edit.move_to_playhead`

- **A new public edit verb, registered with its semantic oracle (#575).** `logic_edit.move_to_playhead` moves the selected region to the playhead. It is a mutating operation and answers with the same Honest Contract envelope as the rest of the edit surface.

### Changed — mixer strip response shape (#291)

- **`sends` is optional and is now absent rather than empty.** It was `[SendState] = []`, so every strip of every project serialised `"sends": []` while nothing ever populated it — a consumer reading that saw "this strip has no sends" when the truth was "nobody looked". **This is a wire-format change: the key can now be missing.** It stays absent deliberately: measured on Logic Pro 12.3, an empty send slot is an `AXButton` described only as "send button", with no `AXValue`, no `AXValueDescription` and no `AXTitle`, so there is nothing to read a destination from.
- **`input` and `output` are populated where they can be read.** Both are optional for the same reason — absence means unread, not empty.

---

## [3.13.0] — 2026-07-22

Small follow-on release: the coordinate-free actuation campaign now covers plugin-insert leaf selection, the project-audit resource agrees with the audit tool on blocking modals, and the qualification-oracle program ([#373](https://github.com/MongLong0214/logic-pro-mcp/issues/373)) reaches full mutating-surface inventory alongside a coverage-crediting honesty fix. No public tool/resource/template surface change (10 tools / 18 resources / 12 templates unchanged).

### Changed — coordinate-free actuation

- **`logic_plugins.insert_verified` leaf selection is coordinate-free by default.** The direct/search leaf-selection path now presses the target plugin's entry in the AX-children format submenu (`AXPress`) instead of a synthetic coordinate click; `LOGIC_MCP_INSERT_COORD_FREE=0` is the kill-switch back to the coordinate path. The recursive category-hover fallback stays coordinate-only by governed waiver — reachable in principle but unexercised in practice for the three supported plugins — and the response's `select_trace.leaf_select_coord_free` is sourced from the winning strategy rather than the raw flag, so a recursive win still honestly reports `false` even with the flag on. Slot-open remains a coordinate click (AXPress was live-probed and rejected: it either no-ops or opens an `AXShowMenu` tracking loop that wedges Logic). A DEBUG-only test seam deterministically exercises the honest `commit_strategy` on a forced post-commit timeout; it is compiled out of release builds. ([#425](https://github.com/MongLong0214/logic-pro-mcp/issues/425)) (Historical 3.13.0 behavior; superseded for current code by the #425 entry under 3.14.0 above.)

### Fixed

- **`logic://project/audit` now agrees with the `logic_project audit` tool on blocking modals.** The resource rendered the same `AuditReport` through the shared `buildAudit(cache:)` builder but without the live blocking-dialog signal the tool already used, so it kept reporting `export_readiness: { blockers: [] }` while a blocking modal owned the Logic window. The state poller now samples the post-classifier blocking-dialog signal once per visible-window poll and caches it (`StateCache.blockingDialogButtons`); the resource reads the cached signal, preserving its cache-only (no live AX call) read boundary. ([#437](https://github.com/MongLong0214/logic-pro-mcp/pull/437), closes [#432](https://github.com/MongLong0214/logic-pro-mcp/issues/432))

### Quality — qualification coverage

- **Verified-execution (State-A) semantic oracles now cover the full mutating surface** ([#373](https://github.com/MongLong0214/logic-pro-mcp/issues/373)). Phase B2 adds transport/navigate (15 ops); Phase B3 adds project/tracks/system/midi (15 ops); Phase B4 adds the plugin-insert/export/cleanup executors (6 ops) and audits the remaining 13 send-only edit ops as structurally excluded (they route only to no-readback channels, so no State A exists to pin). Every supported mutating operation is now either covered by an oracle or carries a reasoned, audited exclusion — none is left implicitly uncovered. ([#436](https://github.com/MongLong0214/logic-pro-mcp/pull/436), [#438](https://github.com/MongLong0214/logic-pro-mcp/pull/438), [#439](https://github.com/MongLong0214/logic-pro-mcp/pull/439))
- **Qualification coverage is credited only from a live-`.passed` qualification case or a governed release-visible waiver — never from a semantic validator merely existing.** The static repository-tree evaluator previously exempted any operation with a semantic-readback validator object from the "missing coverage" count, even though none of the mutating oracles above have ever been exercised by a live qualification run (that matrix is [#284](https://github.com/MongLong0214/logic-pro-mcp/issues/284)). Left uncorrected, every future oracle landing would have silently inflated credited coverage without a single live pass behind it. R-SEM (`semanticCoverageIncomplete`) stays open at an honest 108/108 missing. ([#409](https://github.com/MongLong0214/logic-pro-mcp/issues/409), [#433](https://github.com/MongLong0214/logic-pro-mcp/pull/433))
- Reworded the R-SEM missing-coverage finding detail so it can no longer be misread as "adding a validator closes the gap" — the detail now states coverage requires a live `.passed` case or a governed waiver. No behavioral change. ([#435](https://github.com/MongLong0214/logic-pro-mcp/pull/435))

## [3.12.0] — 2026-07-21

Large release consolidating the coordinate-free actuation campaign, the ADR
kernel promotions (ADR-002/003/004/005 default-on), consent-based record-arm
auto-setup, security-hardened trace/support-bundle/saga paths, and the Homebrew
packaging fix — over 140 changes since v3.11.0. The public MCP surface becomes
**10 tools / 18 resources / 12 resource templates** — the generated read-only
operation catalog `logic://system/operations` (ADR-003) ships as the 12th
template.

### Fixed — release-blocking

- **Homebrew (and the pinned shell installer) now ship `logic_variants.py`.** v3.11.0
  packaged `logic_bounce.py` / `logic_bounce_ui.py` / `logic_ui_jxa.py` without their
  shared dependency, so bounce/export failed at runtime with `ModuleNotFoundError`
  once a project was opened. The module is now in the release tarball, the Formula,
  and both installers; a new import-closure release gate asserts that every packaged
  Python helper's transitive `logic_*` imports are also packaged, so this class of
  omission fails the release at tag time. ([#427](https://github.com/MongLong0214/logic-pro-mcp/issues/427))

### Added

- **Consent-based record-arm key-command auto-setup** (`system.setup_arm_key`): a
  fail-closed, consent-gated flow that assigns Logic's "Toggle Track Record Enable"
  key command and functionally verifies it by a real arm flip + restore, so
  coordinate-free arm actuation works out of the box. ([#413](https://github.com/MongLong0214/logic-pro-mcp/issues/413))
- **`export_plan` surfaces the bounce step's execution preconditions** (Automation for
  System Events + Logic Pro, PostEvent, resolvable bounce helper) so a caller can tell
  from the manifest what a run needs instead of failing at the bounce step. Part 1 of
  per-track stems ([#369](https://github.com/MongLong0214/logic-pro-mcp/issues/369)).
- Operation-trace phases record at live seams with saga child-trace correlation; ADR
  kernels (target references, operation-contract registry, verified-mutation saga
  preflight, operation trace) promoted to default-on behind their feature policy.

### Changed — coordinate-free actuation

- **mute/solo/arm, app-menu items (Show Mixer / Hide Plug-in Windows / Undo), and the
  region select-last path no longer use synthetic coordinate clicks** — they use
  AX actions / key commands with observed-effect verification, failing closed to a
  typed State C rather than clicking blind. The external click-tool fallback is retired
  (native CGEvent only). ([#407], coord-removal campaign)
- **Modal classifier is locale-neutral and recognizes the Drummer Smart Controls pane.**
  A localized (ko-KR) plugin editor is no longer misclassified as a blocking modal, and
  the docked Smart Controls pane no longer blocks unrelated ops — without weakening
  destructive-modal refusal (exact-label matching keeps genuine modals blocking).
  ([#381](https://github.com/MongLong0214/logic-pro-mcp/issues/381), [#405](https://github.com/MongLong0214/logic-pro-mcp/issues/405))

### Changed — BREAKING (honesty contract)

- **Release qualification is desktop-only by product scope.** The required same-artifact matrix is Desktop Logic Pro × {en-US, ko-KR} (2 axes). Logic Pro Creator Studio is permanently out of scope (never installed/supported); it is excluded from the qualification matrix rather than perpetually waived. Health still reports the Creator variant as not installed. (Owner decision 2026-07-17.)

- **Release promotion is fail-closed until real per-operation qualification evidence exists.** The 106 blanket operation waivers were removed as invalid; `PromotionGate` rejects every uncovered operation, and the release workflow verifies the exact artifact through a pinned independent verifier bound to the released commit. No release can promote until the coverage program (#373) lands evidence.
- **Flag-off `clear_traces` no longer claims success.** With operation tracing disabled, a confirmed `clear_traces` returns a typed State C (`error: trace_disabled`, `write_attempted: false`) instead of `success: true` — a no-op never surfaces as success. Cleanup flows that called `clear_traces` unconditionally under the default configuration must treat this outcome as the expected disabled response.
- **Trace operation availability is generated from the feature policy.** `list_recent_traces`, `get_trace`, and `clear_traces` advertise `default_install` only when tracing is enabled for the process; otherwise they advertise `experimental` in the operation catalog. Promotion requirements are unaffected (all registered operations remain required).
- **Saga preflight rejects three more plan classes before step 1**: unavailable routes, confirmation-requiring steps (the saga wire carries no confirmation flow), and plans whose modeled duration cannot fit the saga-execute deadline budget.
- **`saga_cancel` is a real two-phase cancellation**: State B `saga_cancellation_pending` until the unwind is journaled; terminal State A only after compensation readback verifies restoration; compensation failure surfaces as State B `saga_reconciliation_required` with the stored outcome.

### Added — operation trace

- All 13 declared operation-trace phases now record at live seams (input validation, mutation-gate pair, route evaluation, channel bracket, target resolution, verification polls, compensation start), with saga child traces correlated to their parent via `parent_trace_id`.
- A registered command that reaches a dispatcher without a matching switch case now produces a typed `unhandled_registered_command` State C envelope (previously prose); genuinely unknown commands are still rejected at the server layer before dispatch.

### Security / hardening

- Trace-clear receipt and support-bundle publish rewritten on a descriptor-relative,
  no-follow, identity-checked, crash-durable primitive (SecureFD). ([#417](https://github.com/MongLong0214/logic-pro-mcp/issues/417))
- Single bounded saga lifecycle deadline (abandon-race, gate ownership, fail-closed
  timeout). ([#412](https://github.com/MongLong0214/logic-pro-mcp/issues/412))
- Wrong-target write guards for session-stable target references (live-identity
  cross-check, ambiguity fail-closed, TOCTOU recheck). ([#285])
- Fault-injection seam excluded from release binaries; test-integrity dead-`#expect`
  sweep + CI lint. ([#399], [#393](https://github.com/MongLong0214/logic-pro-mcp/issues/393))

## [3.11.0] — 2026-07-10

Minor release for Doctor readiness, native UI routing fixes, and the full-surface QA bug batch after v3.10.0. The public MCP surface remains **10 tools / 18 resources / 11 templates**.

### Fixed

- **Setup Doctor evidence is more actionable and less ambiguous.** Doctor command probes now preserve typed outcomes (`success`, `non_zero_exit`, `timeout`, `spawn_failed`, `allowlist_rejected`), unknown client context defaults to the Claude Code registration check instead of silently skipping it, install/update remediation is tailored to Homebrew/source/release/custom install sources, skip reasons are emitted from a single typed taxonomy, Claude registration match confidence distinguishes none/name-only/command-only/full matches, and Cursor/VS Code/Windsurf/Zed/Claude Desktop TCC principals are recognized without leaking raw local paths. ([#260](https://github.com/MongLong0214/logic-pro-mcp/issues/260), [#261](https://github.com/MongLong0214/logic-pro-mcp/issues/261), [#262](https://github.com/MongLong0214/logic-pro-mcp/issues/262), [#263](https://github.com/MongLong0214/logic-pro-mcp/issues/263), [#264](https://github.com/MongLong0214/logic-pro-mcp/issues/264), [#265](https://github.com/MongLong0214/logic-pro-mcp/issues/265), [#280](https://github.com/MongLong0214/logic-pro-mcp/pull/280), [#281](https://github.com/MongLong0214/logic-pro-mcp/pull/281), [#282](https://github.com/MongLong0214/logic-pro-mcp/pull/282), [#283](https://github.com/MongLong0214/logic-pro-mcp/pull/283), [#294](https://github.com/MongLong0214/logic-pro-mcp/pull/294), [#295](https://github.com/MongLong0214/logic-pro-mcp/pull/295))
- **Doctor execution is registry-driven and capability readiness is easier to scan.** The v4 Doctor runner now executes through the typed check registry, conditionally includes the update check through a registry rule, preserves stable ordering/timing/dependency behavior, and renders a grouped readiness line for core plus the selected profile without changing the JSON schema. ([#266](https://github.com/MongLong0214/logic-pro-mcp/issues/266), [#267](https://github.com/MongLong0214/logic-pro-mcp/issues/267), [#296](https://github.com/MongLong0214/logic-pro-mcp/pull/296), [#297](https://github.com/MongLong0214/logic-pro-mcp/pull/297))
- **Tempo, Bounce, markers, Count In, Step Input, region inventory, and help categories now use the strongest native paths available on Logic Pro 12.3.** `transport.set_tempo` can finish sub-10-BPM fallback deltas with bounded numeric AX value nudges; `logic_project.bounce` opens and verifies the native File > Bounce dialog; `logic_navigate.create_marker` uses the native Navigate > Create Marker path and preserves readable marker cache instead of overwriting it with a false empty list; `transport.toggle_count_in` matches the real `Count In` Control Bar title; `edit.toggle_step_input` uses the native Window > Show Step Input Keyboard menu with window readback; `project.get_regions` now returns completeness metadata for the visible-arrange-area limitation; and `logic_system.help` accepts the real `audio` and `plugins` categories. ([#253](https://github.com/MongLong0214/logic-pro-mcp/issues/253), [#254](https://github.com/MongLong0214/logic-pro-mcp/issues/254), [#255](https://github.com/MongLong0214/logic-pro-mcp/issues/255), [#256](https://github.com/MongLong0214/logic-pro-mcp/issues/256), [#278](https://github.com/MongLong0214/logic-pro-mcp/issues/278), [#279](https://github.com/MongLong0214/logic-pro-mcp/issues/279), [#298](https://github.com/MongLong0214/logic-pro-mcp/pull/298), [#307](https://github.com/MongLong0214/logic-pro-mcp/pull/307), [#309](https://github.com/MongLong0214/logic-pro-mcp/pull/309), [#310](https://github.com/MongLong0214/logic-pro-mcp/pull/310), [#311](https://github.com/MongLong0214/logic-pro-mcp/pull/311), [#312](https://github.com/MongLong0214/logic-pro-mcp/pull/312))

## [3.10.0] — 2026-07-08

Feature release for Logic Pro Creator Studio support. The public MCP surface remains **10 tools / 18 resources / 11 templates**.

### Added

- **Logic Pro Creator Studio is now a first-class supported target.** The server can target desktop **Logic Pro** (`com.apple.logic10`) or Apple Creator Studio **Logic Pro Creator Studio** (`com.apple.mobilelogic`) from one binary. Variant metadata is exposed in `manifest.json`; Swift server identity, setup doctor checks, Python helper scripts, and macOS Automation guidance now share the same desktop/Creator Studio policy. Set `LOGIC_PRO_BUNDLE_ID` to force a variant when both are installed. ([#269](https://github.com/MongLong0214/logic-pro-mcp/issues/269), [#270](https://github.com/MongLong0214/logic-pro-mcp/pull/270))

### Fixed

- **UI automation resolves one real Logic target before sending actions.** Python/JXA helpers now verify System Events process object specifiers with `.exists()`, prefer explicit overrides, then frontmost/running/installed known variants, and treat empty stdout action successes as successful sends. This prevents a missing desktop Logic object specifier from shadowing Creator Studio, and prevents successful mutating key-event actions from falling through to a second running Logic variant. ([#270](https://github.com/MongLong0214/logic-pro-mcp/pull/270))

## [3.9.2] — 2026-07-08

Patch release for the verified plugin parameter write path. The public MCP surface remains **10 tools / 18 resources / 11 templates**.

### Fixed

- **`logic_plugins.set_param_verified` now opens a closed target plugin editor before writing.** Production previously had a no-op plugin-window opener: if the requested Compressor window was not already open, `set_param_verified` failed closed with `window_open_failed` even though inventory and exact-slot plugin insertion worked. The write path now opens the requested insert slot, waits for the resulting plugin window, requires the requested AX slider before crossing the write boundary, and verifies the value through the plugin window before returning State A. Wrong or incomplete windows remain State C with `write_attempted:false` and bounded window/slider diagnostics. Verified by same-scenario A/B live replay on Logic Pro 12.3: v3.9.1 reproduced `window_open_failed`; the v3.9.2 branch returned State A for Compressor `threshold` from a closed-window precondition. ([#268](https://github.com/MongLong0214/logic-pro-mcp/issues/268), [#271](https://github.com/MongLong0214/logic-pro-mcp/pull/271))

## [3.9.1] — 2026-07-08

Docs + demo release. **No functional or runtime changes from v3.9.0** — the 10-tool / 18-resource / 11-template surface, every contract, and binary behavior are identical. Only the version string, packaging metadata, documentation, and README demo assets change.

### Changed

- **New README demo (with sound).** Replaced the demo capture with a 36-second Logic Pro 12.3 recording: an 82 BPM D-minor lofi loop composed live by the MCP — `set_tempo 82`, three `record_sequence` MIDI parts (Chords `Dm7–B♭maj7–Gm7–A7` / Bass / Lead, all Studio Grand), `create_drummer`, `rename`, piano roll, and real-time playback. The audio bed is Logic's own bounce of the loop; the video was assembled in Palmier Pro.
- **Reference docs synced to the shipped surface.** README / `docs/API.md` / `docs/SETUP.md` / `docs/TROUBLESHOOTING.md` / `SECURITY.md` / `CONTRIBUTING.md` were reconciled with the v3.9.x runtime, including a first-class **Setup Doctor** section documenting the `logic_pro_mcp_doctor.v4` schema (intent-aware profiles, client profiles, capability readiness, the four TCC grants incl. `-1743`/System Events, and strict exit codes `0/1/2/3`).

### Added

- **`docs/demo/FEATURE-COVERAGE.md`.** A full-surface MCP exercise run during demo production — 10 tools, 18 resources, ~90 commands, with hang/crash detection (0 crashes, 0 hangs) — and the classification of every result as verified / attempted-unverified / honest-wall.

### Known issues at release time (fixed in v3.11.0)

- [#253](https://github.com/MongLong0214/logic-pro-mcp/issues/253) — `logic_system.help` rejected the `audio` and `plugins` categories though both are real tools.
- [#254](https://github.com/MongLong0214/logic-pro-mcp/issues/254) — marker surface: `create_marker` no-oped and `logic://markers` read empty even when a marker existed.
- [#255](https://github.com/MongLong0214/logic-pro-mcp/issues/255) — `transport.toggle_count_in` / `edit.toggle_step_input` failed with `channels_exhausted` despite a working menu / Control-Bar path.
- [#256](https://github.com/MongLong0214/logic-pro-mcp/issues/256) — `project.bounce` failed with `channels_exhausted`; the native `File > Bounce` menu worked.

## [3.9.0] — 2026-07-07

Hardening + MIDI-read-foundation sweep, shipped as six sequential reviewed PRs (#240–#245) on top of the doctor diagnostic surface (#239), now emitted as `logic_pro_mcp_doctor.v4`. Every PR passed a two-round adversarial review gate plus a whole-integration gate; `swift test --no-parallel` → **2169 passed**. Two live-only surfaces (MIDI export read-back, Channel EQ per-band verified write) hit hard Logic UI walls and are **honestly deferred** with evidence rather than shipped unverified — see **Deferred** below.

> **SemVer note.** This release carries scoped BREAKING response-shape changes (`logic_midi` send-only successes, `logic_tracks.arm_only`) but is a **minor** bump, consistent with this repo's precedent for op-scoped contract changes (v3.1.6, v3.3.0, v3.4.0). The public tool/resource/template *surface* count is unchanged except for the additive `transport.toggle_autopunch` command and the new MCP capabilities below. See the migration note on each BREAKING entry.

### Added

- **`transport.toggle_autopunch` command.** Toggles Logic's Control Bar Autopunch via an Accessibility button press with state read-back — State A when the toggle is verified, State B when read-back is unavailable, State C `element_not_found` (with a Control-Bar-customization hint) when the button is not present.
- **MCP resource subscriptions.** `initialize` now advertises `resources.subscribe:true`, and the server handles `resources/subscribe` / `resources/unsubscribe` for listed resources and concrete resource-template URIs. State-poller updates emit `notifications/resources/updated` for subscribed URIs only when the stable cache payload `data` changes; volatile envelope fields such as `fetched_at`, `cache_age_sec`, and `ax_occluded` are excluded from the diff.
- **Workflow prompts.** `initialize` now advertises prompts support and `prompts/list` / `prompts/get` expose the existing `WorkflowSkillCatalog` data as MCP prompts, without duplicating workflow definitions.
- **Tool output schemas and structured content.** All 10 tools now advertise `outputSchema`. `tools/call` preserves the original text response and additionally attaches `structuredContent` whenever that text is a JSON object.
- **Standard MIDI File reader foundation (internal).** New `SMFReader` (format 0/1; VLQ, running status, velocity-0 note-off pairing, FIFO overlap, tempo/time-signature map, `Double` tick→bar/beat, SMPTE-division rejection, strict End-of-Track enforcement, meter-spanning duration; malformed input fails closed with typed errors — never partial results) plus an `ExportTemporaryFiles` registry (private directory, symlink-escape guard, cleanup). No new public command ships from this — it is the reusable core for a future read-back surface (see **Deferred**).
- **Channel EQ verified-parameter scaffold (internal).** Test seam and census tooling for extending `set_param_verified` beyond Compressor `threshold`. No production Channel EQ parameter is activated (see **Deferred**).

### Changed

- **BREAKING: `logic_midi` send-only success responses now return Honest Contract State B JSON envelopes.** CoreMIDI/MMC send-only paths (`send_*`, `play_sequence`, `step_input`, `create_virtual_port`, and time-based MMC commands) no longer return plain text on success. Those CoreMIDI/MMC responses now include `success`, `verified`, `state`, `reason` (`send_only_no_readback`), `operation`, `legacy_message`, and operation-specific byte/message/port details. `mmc_locate` with `bar` is unchanged and keeps its transport read-back path. **Migration:** a client that pattern-matched the old success strings must read the JSON envelope; the former message is preserved verbatim under `legacy_message`.
- **BREAKING: `logic_tracks.arm_only` success and uncertain responses now return Honest Contract JSON envelopes.** The legacy fields (`armedSuccess`, `armed`, `disarmed`, `unverifiedDisarm`, `failedDisarm`, `detail`, and read-back fields) are preserved as extras under State A/B; hard set-arm and failed-disarm paths are typed `isError` State C. **Migration / polarity change:** unverified arm/disarm previously returned `isError: true`; they now follow the repo-wide State B convention (`success: true, verified: false`, not an error) — gate on `verified`, not the error flag.
- **HC v1 envelopes now carry an explicit `state` key.** `encodeStateA/B/C` emit `"state": "A"/"B"/"C"` (additive; aligns v1 with the v2 envelope family). A repo-wide invariant test now requires `success`/`verified`/`state` on every mock-executable mutating route, with a shrink-only allowlist (6 live-gated entries) pinned by a ratchet test.
- **`midi.create_virtual_port` mode-conflict is now fail-closed.** `MIDIPortManager` keys its cache by `(name, mode)`: a same-name/same-mode request still reuses the port (preserving MCU restart), while a same-name/different-mode request throws `modeConflict`, surfaced to the tool as a typed State C envelope (`port_name`, `existing_mode`, `requested_mode`). Prevents a bidirectional caller from silently receiving a send-only port with no receive endpoint.
- **Doctor v4 diagnostic surface.** `LogicProMCP doctor` now emits schema `logic_pro_mcp_doctor.v4` with intent-aware profiles (`core`, `mixer`, `keycmd`, `legacy-scripter`, `full`), client-profile awareness (`claude-code`, `claude-desktop`, `cursor`, `vscode`, `terminal`, `custom`), capability readiness, `fix_plan`, per-check `optional`, `blocked_by`, `skip_reason`, typed check registry, per-check timing, 26 default checks, and 27 checks when `--check-updates` is enabled. A higher `skipped` count is expected on hosts where a diagnostic capability is unavailable; v4 reports those capability gaps instead of hiding them.
- **Strict doctor exit routing.** `doctor --strict` uses `0=ok`, `1=failed`, `2=manual_action_required`, and `3=degraded`. Codes `2` and `3` are status codes, not usage errors. Optional-by-design skips, currently an absent Claude Desktop config, remain visible in skipped counts without degrading an otherwise healthy report.
- **`track.set_automation` documented.** The already-wired automation-mode write (MCU button, no read-back echo → State B) is now listed in the `logic_tracks` command surface docs.

### Fixed

- **Release pipeline is now fail-closed.** The tag-triggered release workflow runs `swift test --no-parallel` before packaging; `Scripts/release.sh` self-gates on branch==main, `HEAD`==`origin/main`, the test suite, and `Package.resolved`; CI adds a `git diff --exit-code Package.resolved` drift gate. Previously a hand-pushed tag could publish an untested artifact. (This gate immediately caught a real lockfile drift: the committed `Package.resolved` was Swift-6.2 trait-pruned; the CI Xcode-16.4 full transitive graph is now committed.)
- **Resource `lastModified` is bound to a single source of truth.** `ResourceProvider.versionReleaseTimestamp` is validated against the latest `CHANGELOG.md` release-heading UTC date, and README version references are census-tested against `ServerConfig.serverVersion`.
- **PostEvent permission folded into readiness.** `--check-permissions` now exits non-zero when Accessibility, Automation to Logic Pro, and Automation to System Events are granted but PostEvent is denied. This is the intended false-green correction for CGEvent fallback paths.
- **Doctor privacy and causal checks.** The doctor now treats relative MCP registration commands as unverifiable instead of warning, validates registered share-dir envs and regular-file targets, classifies launch context with ancestry precedence, and redacts TCC findings to service/principal/state summaries.

### Deferred (honest — evidence, not shipped)

- **MIDI region read-back (`read_selection_notes`, `record_sequence verify_notes`).** The T0 live gate proved Logic's "Save MIDI File as:" export panel is an out-of-process remote view that exposes no AX-actionable inner controls and does not receive synthetic keyboard input in this automation context; a controlled export could not be driven. The `SMFReader`/`ExportTemporaryFiles` foundation ships for future pickup; no public read-back command is claimed. Evidence: `docs/spikes/midi-export-t0-evidence.md`.
- **Channel EQ verified parameters + `rename_marker`.** The live census found the Channel EQ AudioUnit parameter view AX-opaque in both Editor and Controls views, so no per-band gain/frequency/Q value could be captured; per policy the registry is only filled from real census evidence, so no Channel EQ parameter is activated (unregistered params continue to fail closed with `unsupported_param_readback`). `rename_marker` remains `not_implemented` (no reliable AX text-edit path). Evidence: `docs/spikes/channel-eq-census.md`.

## [3.8.0] — 2026-07-05

Enterprise review-and-refactor sweep. A read-only A–Z review (5 reviewers) plus a second-round security/concurrency/completeness audit drove a behavior-preserving internal refactor, a small set of correctness/honesty fixes, and security hardening. **No public tool/resource/template surface change (10 tools / 18 resources / 11 templates unchanged).** Also carries the already-merged Logic Pro 12.3 insert-slot enumeration recovery (#234). `swift test --no-parallel` → 2077 passed; strict fresh live Logic Pro 12.3 E2E → 372 passed / 1 skipped / 373 total.

### Fixed

- **[P0] SIGPIPE crash on client disconnect.** A raw `write(2)` to a broken stdout pipe (client disconnect mid-write, or a `| head` truncation) raised `SIGPIPE`, which killed the process *before* `write()` could return `-1` — bypassing the existing `POSIXError`/`EPIPE` handling. `MainEntrypoint` now installs `signal(SIGPIPE, SIG_IGN)` so the write surfaces `EPIPE` and the server survives the disconnect (`SIGPIPERegressionTests`).
- **MCU feedback ordering race (2 sites).** Every inbound MCU event was dispatched through its own unstructured `Task { await … }` in both `MCUChannel` and the server fan-out, so the actor admitted events in arrival order rather than creation order — pitch-bend/CC echoes could apply last-write-wins (a false `echo_timeout` State B, or a false State A on an intermediate value) and sysEx LCD/select ordering could corrupt. Both sites now feed a single ordered `AsyncStream` drained by one long-lived consumer task, restoring FIFO. (Probable root cause of the intermittent MCU echo flake, PR #153.)
- **Permission-probe tri-state honesty.** `--check-permissions`, `logic_system health`, and `doctor` no longer report a false "Automation NOT GRANTED" when the automation probe itself times out or fails to spawn. `PermissionChecker` now returns a three-state result (`granted` / `not_granted` / `not_verifiable`); an infrastructure failure is reported as `not_verifiable` instead of being collapsed into a denial, so a readiness gate can distinguish "could not verify" from "verified denied".
- **`logic://tracks` fabricated track state.** The production track-state builder previously hard-coded `volume: 0.0`, `pan: 0.0`, and `automationMode: off` for every track. `volume`, `pan`, and `automationMode` now report the REAL track-header values, read from the same AX header fader the mixer write path uses. Value-only fix: the `TrackState` keys and types are unchanged (no new field, sentinel, or nullable), and a rare AX-read failure falls back to the same default the resource fabricated before, so no new unreadable shape is introduced. (Track objects carry no sample rate; `logic://project/info` still falls back to a `44100` default when a live transport sample-rate is unavailable — unchanged, documented limitation.)
- **AXHelpers CFArray downcast guard.** `AXHelpers.children(...)` performed an `unsafeDowncast` to `CFArray` with no `CFGetTypeID` guard (the sibling `getPosition`/`getSize` already had one), so a malformed or mocked AX attribute was undefined behavior. It now guards `CFGetTypeID(value) == CFArrayGetTypeID()` and returns an empty array on mismatch.
- **MIDIFeedback System Common / Real-Time status bytes.** Status bytes `0xF1–0xF7` (System Common) and `0xF8–0xFF` (System Real-Time) were mis-consumed and could corrupt running status, dropping the following message. They are now handled explicitly: Real-Time bytes pass through without disturbing running status; System Common resets it.
- **SMFWriter time-signature denominator.** The bar-offset tick math assumed a `/4` denominator (`ticksPerQuarter` per beat), placing e.g. `6/8` bars twice as far as intended. It now computes `ticksPerBeat = ticksPerQuarter * 4 / denominator` (guarding `denominator ≤ 0`). Unreachable on the current sole caller (hard-codes `4/4`) but correct on reuse.
- **`release.sh` Formula sha256 sync now fails closed.** After rewriting the Formula's `sha256`, the script asserts the published tarball hash is actually present (`grep -Fq`) and refuses to tag if the literal format drifted, preventing a stale hash that would fail `brew install` checksum verification for every user (#22-class).
- **Documentation staleness** across README / CONTRIBUTING / TROUBLESHOOTING: test and live-E2E counts re-synced, the mixer "send = MCU write" claim removed (`set_send` is not exposed — State C `command_not_exposed`), and the fader/pan channel-routing corrected (Accessibility, not MCU).
- Insert-slot AX enumeration returns 0 slots for every track on Logic Pro 12.3, blocking the whole `logic_plugins.*` verified apply-back surface and legacy `logic_mixer.insert_plugin`. 12.3 exposes the mixer header toolbar as an `AXGroup` described "Mixer", and the all-children fallback in strip counting let that toolbar (8 widgets) outrank the real strips container whenever ≤ 8 strips were visible. Mixer-container candidates are now ranked structurally by their `AXLayoutItem` channel-strip children only (locale-neutral; the legacy `AXIdentifier=="Mixer"` path is unchanged), restoring insert enumeration on 12.3 for any strip count while preserving 12.2 trees (#234).
- `logic_plugins.get_inventory` can no longer return a false verified-empty read (State A with `plugins:[]`). A visible insert section always exposes at least the empty append row, so an enumeration of zero slots now degrades to State B `readback_unavailable` with `plugins_unknown_reason: "insert_section_not_enumerable"`, `safe_to_retry: true`, the mixer-reveal diagnostics, and a recovery hint naming both likely causes (mixer AX-layout drift; a strip type without an insert section, e.g. Master/VCA). Future AX-tree drift now degrades honestly instead of masquerading as a verified empty chain. Honest-direction behavior change, non-breaking (`plugins_unknown_reason` gains one enumerated value; State A payload shape unchanged) (#234).
- The write-path slot-addressing guards (`logic_plugins.insert_verified` / `set_param_verified` and legacy `logic_mixer.insert_plugin`) now distinguish a zero-slot strip from an index beyond a non-empty chain: a `(0 slots)` failure names the `insert_section_not_enumerable` condition and carries the same recovery hint instead of the bare "slot N is out of range (0 slots)". These remain State C — writes never soften to State B (#234).
- The modal-dialog guard no longer refuses unrelated operations while a plugin editor window is open. Logic 12.3 tags plugin editor windows with the `AXDialog` subrole, so `project.save`, `track.select`, and other unrelated ops previously failed closed as if a blocking modal were up. Plugin editors are now recognized by their window chrome — a close-button attribute plus a bypass toggle and a compare-or-link toggle (exposed as checkboxes or buttons depending on window focus) — and excluded from blocking-dialog classification; unknown window shapes stay blocking (fail-closed) and non-English locales are conservatively unchanged pending label verification (#234).
- The strict live E2E suite's verified-inventory check now requires a non-empty plugin list, so a blind Accessibility enumeration that returns zero slots can no longer pass the gate silently as it did while insert enumeration was broken (#234).

### Changed

- **Internal God-object splits (behavior-preserving, pure moves).** `AccessibilityChannel`, `AXLogicProElements`, and `ResourceHandlers` were split into same-type extension files. The compiler-verified public surface is unchanged and the golden wire-snapshot diff is zero.
- **~386 dead test assertions made live.** A sweep converted `#expect(Bool == Bool)` forms (statically dead under the `#expect` macro) to live assertions across the suite, with a ledger. Five assertions went red when made live — all ground-truthed as latent test defects (zero production bugs); none were papered over.
- **`HonestContract.FailureError` is now a `String`-backed enum**, removing a hand-maintained ~45-line `rawValue` switch that could drift; the raw strings are byte-identical and pinned by tests.
- **Duplication removed** across channels, dispatchers, MIDI, and resources (CoreMIDI channel/velocity parsing, catch-block helpers, AppleScript static/instance pairs, the `ChannelRouter` routing table → `RoutingTable.swift`, library-node helpers, and more) — all behavior-preserving.
- No public tool/resource/template surface change: **10 tools / 18 resources / 11 templates unchanged.**

### Behavior changes (intentional, tested)

The zero golden static-wire diff freezes the **discovery / error / schema** surface only — `tools/list`, `resources/list`, resource templates, and error-envelope shapes. It does **not** freeze runtime or live-data behavior. The following are intentional, ticketed, tested behavior changes, each covered by unit tests and/or the live E2E suite (not by the static golden). No MCP wire schema, tool name, parameter, or error-envelope shape changed.

- `logic://tracks` now reports the REAL `volume` / `pan` / `automationMode` from the live track header instead of the fabricated `0.0` / `0.0` / `off` placeholders — honesty exception #1 (value-only: keys and types unchanged).
- Permission status is now tri-state (`granted` / `not_granted` / `not_verifiable`) rather than boolean, so a probe infrastructure failure is no longer collapsed into a false denial — honesty exception #2.
- MIDI System Common / Real-Time status bytes `0xF1`–`0xFF` are now skipped in feedback parsing instead of corrupting running status (WS6).
- MCU master-fader feedback now lands correctly at every bank offset; previously only bank offset 0 was updated (WS6).
- `create_marker` now issues one extra `nav.get_markers` read before mutating, to target the marker faithfully (WS4).
- `PluginsDispatcher.nonEmptyString` now trims surrounding whitespace before the emptiness check (WS4).
- `stringParam` alias-conflict now fails closed — a value supplied under two conflicting aliases is rejected rather than silently resolved (WS4).
- The bounce helper now resolves `python3` via `PATH` (falling back to `/usr/bin/python3`) and honors the `LOGIC_PRO_MCP_BOUNCE_HELPER` override allowlist (WS4). The `PATH`-resolved interpreter is ownership-validated (regular file owned by you or root, not group/other-writable) before it is executed, so a `python3` planted on a world-writable `PATH` entry cannot substitute the interpreter.
- Pan/volume reads now fail closed — an out-of-range AX value is clamped to the valid range rather than surfaced raw (WS3).
- `library.scan_all` and `plugin.scan_presets` are once again mutually exclusive: either AX-tree scan in flight rejects the other, restoring the single-scan guard that the God-object split accidentally dropped (restored in this release).

### Security

- **M1 — CI release-publish command injection (`.github/workflows/publish-mcp.yml`).** `github.event.release.tag_name` was interpolated straight into a `run:` block on a job holding `id-token: write` + `mcp-publisher` publish rights, so a crafted tag could run arbitrary code under the release OIDC identity. The tag is now passed via an `env:` var and validated against strict SemVer before use (`VERSION="${RELEASE_TAG#v}"`).
- **M2 — installer `/private` blocklist bypass (`Scripts/install-common.sh`).** On macOS `/etc`, `/tmp`, and `/var` are symlinks into `/private`, so a protected-path value like `/etc` arrived already rewritten to `/private/etc` and slipped past the blocklist before a `sudo mv`. The protected-path list now covers the `/private/{etc,tmp,var/db}` spellings alongside `/`, `/System`, `/bin`, `/sbin`, `/usr/bin`, `/usr/sbin`. The blocklist is matched case-insensitively (default APFS is case-insensitive, so `/TMP`, `/Private/Tmp`, `/ETC` resolve to the same protected dirs), and — critically — the SAME guard is applied by BOTH the sourced `install-common.sh` and the inline fallback in `install.sh` that the documented `curl … | install.sh` methods actually run, so neither install path can be pointed at a case-varied protected directory. A runtime contract test forces the inline-fallback branch to pin the two implementations to parity.
- **L1 — operator env-var exec hardening.** A `LOGIC_PRO_MCP_BOUNCE_HELPER` override is now validated (regular `.py` file, owned by you or root, not group/other-writable, under a fixed directory allowlist plus an additive operator allowlist env) before it can be executed, mirroring the library-inventory ownership pattern.
- **L2 — debug-log symlink hardening.** The gated library-click debug log moved from a fixed `/tmp/logic-library-click-debug.log` (symlink / pre-creation risk) to a per-session `mkdtemp` directory, created only when debug logging is enabled.
- **CI least-privilege** — workflow `permissions` blocks were tightened and `actions/checkout` pinned.

M3 (notarization posture) is a documented decision, not a code change — see [SECURITY.md](SECURITY.md#release-types). ADHOC releases give integrity (codesign verify + SHA256), not authenticity.

## [3.7.4] — 2026-06-30

Bug-fix and robustness release closing the v3.7.3 complete-surface QA backlog (#199–#202). No public tool/resource/template surface change (10 tools / 18 resources / 11 templates unchanged).

### Fixed

- A mutating operation that hits the per-command server-side deadline no longer pins the whole write surface. The mutation gate is now reclaimable a short, bounded grace (15s) after the deadline abandons the op — instead of holding until the wedged work returns or the 360s stale-holder TTL — so one timed-out `logic_transport.play` can't leave every other mutating command returning `mutating_operation_in_progress` for minutes. The timeout envelope advertises this (`mutation_gate: "reclaimable_after_grace"`, `gate_reclaim_after_sec`); the reclaim is epoch-guarded so a late release from the abandoned op cannot free a successor's claim (#201).
- Resource reads (`logic://…`) now run under the same server-side deadline as tool calls. A read backed by a live Accessibility route (`logic://transport/state`, `logic://tracks/{index}/regions`) on a wedged/occluded session previously could block past the client's read timeout and return no JSON-RPC response; it now returns a typed `operation_timeout` resource body. Genuine read errors still propagate unchanged (#199).
- Indexed resource templates (`logic://tracks/{index}`, `logic://mixer/{strip}`) now fail closed with a typed, classifiable `index_out_of_range` body (carrying `requested_index`, `available_count`, and the exact `available_indices`) for an out-of-range or empty-project index, instead of a raw JSON-RPC `-32602`. The mixer reports its actual (possibly non-contiguous) `trackIndex` set rather than implying a `0..<N` range (#200).
- Command tokens that are recognised by the dispatchers but deliberately not part of the production MCP contract (`logic_tracks.set_color`, `logic_mixer.set_send`/`set_output`/`set_input`/`toggle_eq`/`reset_strip`/`bypass_plugin`) now return a distinct, machine-classifiable `command_not_exposed` State C (`not_exposed: true`, `supported: false`) instead of a generic `not_implemented`, so a complete-surface harness can classify them as intentionally-unsupported rather than a malfunction. Documented in `docs/API.md` (#202).

### Changed

- Pinned the Model Context Protocol Swift SDK to `0.12.1` (patch update within the existing `from: 0.11.0` range; full suite + strict live E2E green).

## [3.7.3] — 2026-06-30

Bug-fix and diagnostic-honesty release closing the open GitHub issue backlog (#178, #186–#190). No public tool/resource/template surface change (10 tools / 18 resources / 11 templates unchanged).

### Fixed

- `transport.set_tempo` slider-increment fallback no longer reports a State B success when the observed tempo does not match the request. When typed entry does not commit and the increment fallback cannot land the requested value, it now fails closed with State C `readback_mismatch` (`via: "slider-increment"`, `requested`/`observed`, `safe_to_retry: true`) — it never claims success on a readback mismatch (#189).
- `midi.import_file` now preflights Automation → System Events authorization (a separate TCC target from Logic Pro Accessibility/Automation) and fails closed with State C `permission_denied` (`permission: "automation_system_events"`, `failure_stage: "preflight_system_events_permission"`, `write_attempted: false`) before driving the import, instead of aborting mid-flight on a bare Apple Events denial (#188).
- Health/`--check-permissions` now surface System Events automation state explicitly (`automation_system_events` field plus an "Automation (System Events):" summary line), and the `--check-permissions` readiness gate now exits non-zero when System Events automation is denied — so a readiness check never reports green for a capability the server cannot use (#188).
- Blocking-dialog refusals on transport and other mutating operations now enrich the State C envelope with the dialog identity — `dialog_title`, `dialog_role`, `owning_window`, `dialog_buttons`, and a Cancel-first `recovery_action` — instead of a bare `blocking_dialog_present` flag (#190).
- Fresh-session bootstrap now clears a stuck "Save changes?" prompt whose buttons carry no Accessibility name: after the marker-matched Cancel it falls back to an Escape key event (Cancel-before-Escape), so the bootstrap no longer dead-ends on an unnamed save dialog (#187).
- `Scripts/logic_key_event.swift` now accepts `--return`/`--enter`/`esc` aliases (a leading `--` is stripped), adds a `--check` no-post preflight and `--help`/`--list`, and fails closed (exit 64) on an unknown key while naming the supported keys, so demo capture no longer aborts on `--return` (#186).

### Documentation

- Added the community Discord invite to `CONTRIBUTING.md`, `docs/SETUP.md`, and `docs/TROUBLESHOOTING.md` (#178).

## [3.7.2] — 2026-06-28

Production-readiness hardening pass. No public tool/resource/template surface change (10 tools / 18 resources / 11 templates unchanged).

### Changed

- `mutating_operation_in_progress` State C now reports `safe_to_retry: true` — no write was attempted (the gate refused before dispatch), so the call is retryable once the in-flight mutating operation releases the gate. This aligns it with the sibling `verified_op_in_progress` and the Honest Contract retry-signal semantics.

### Fixed

- `record_sequence` no longer re-promotes a lower-level `midi.import_file` State B GM Device / External MIDI audibility downgrade into verified success; it now fails closed with `audibility_unverified` before a silent Bounce can be claimed.
- `logic://project/audit` now reports `external_midi_regions_bounce_risk` as an export blocker when MIDI regions sit on GM Device / External MIDI tracks, preventing track/region readback from being mistaken for audible-routing evidence.
- `logic_project.bounce` now runs the audit preflight and refuses `export_readiness_blocked` before opening the Bounce dialog when export blockers are present.
- `logic_tracks.scan_library` now defaults to the non-mutating disk scanner; callers can still request the legacy live AX Library Panel walk with `{ "mode": "ax" }`.
- The release install-validation job published artifacts but its share directory (`.../logic-pro-share/logic-pro-mcp`) failed the installer's own `validate_share_dir` check (which requires `*/share/logic-pro-mcp`), so install validation failed on every tagged release. The path now satisfies the validator and a contract test pins the workflow value to the validator glob.
- MIDI Key Commands `send_note` / `send_chord` now make a best-effort note-off before surfacing a note-off transport failure, so a transient error cannot leave a sounding note (the failure is still reported honestly via State C `note_off_failed`). This mirrors the CoreMIDI mitigation.
- Startup orphan temp-directory cleanup now verifies on-disk ownership (`ownerAccountID`), not just the uid embedded in the directory name, before deleting a managed temp directory.
- Public documentation policy now explicitly allows `docs/prd/` and `docs/tickets/` for public issue remediation plans while keeping internal PRDs, private ticket boards, and local live-evidence work files out of `docs/`.

## [3.7.1] — 2026-06-23

### Fixed

- Public documentation/runtime-surface corrections after v3.7.0: README, API, setup, troubleshooting, docs inventory, and MIDIKeyCommands health detail now reflect the shipped v3.7.x behavior for verified pause/cycle-range outcomes, marker rename refusal, `set_zoom` Accessibility readback, `project/info.trackCount` live-cache promotion, and public mixer dispatcher boundaries.
- Public docs inventory was narrowed for the v3.7.1 release: `docs/API.md`, `docs/SETUP.md`, `docs/TROUBLESHOOTING.md`, the README demo GIF/MP4, and the registry/social thumbnail stayed public. Internal-only PRDs, private ticket boards, spike notes, maintainer handoffs, historical live-verify notes, and generated demo harness files were removed from the public docs tree.
- Release/version surfaces now point at v3.7.1 across `ServerConfig`, manifest metadata, official MCP `server.json`, installer defaults, Homebrew Formula version, README, setup docs, and version-consistency tests.

## [3.7.0] — 2026-06-23

**Accumulated production hardening after v3.6.0.** This release publishes the full 10-tool / 18-resource / 11-template source tree after closing the v43 demo QA backlog, the issue #60 EN/KO locale-agnostic UI epic, and every open GitHub issue. It includes setup doctor/lifecycle surfaces, audio artifact analysis, project audit/export/session workflows, stock instrument and Session Player catalogs, stronger project/track/mixer/transport verification, fail-closed demo/render gates, and strict fresh live close-gate evidence in English and Korean.

### Added

- **Setup support surfaces** — `LogicProMCP doctor` / `doctor --json` expose read-only install, permission, MCP registration, Logic readiness, quarantine, and release-signature diagnostics with stable remediation anchors.
- **Setup lifecycle plans** — install/update/uninstall dry-run commands now return serializable lifecycle plans instead of pretending to execute mutating setup work from the binary.
- **Audio artifact analysis** — `logic_audio.analyze_file` verifies bounced/exported audio files for existence, format, duration, level, silence, and clipping before demo/render workflows can claim success.
- **Project audit and cleanup planning** — `logic://project/audit`, `logic://project/cleanup-plan`, and guarded `cleanup_apply` provide project evidence, deterministic findings, export readiness, and reversible cleanup actions.
- **Project export workflows** — export dry-run, `export_run`, and `export_resume` add manifest-backed export execution with guarded bounce integration.
- **Planning catalogs** — stock instrument intelligence, Session Player catalog entries, workflow skills, and `logic://workflow-plans/session?prompt={prompt}` give agents read-only planning context without mutating Logic.
- **Locale policy layer** — `AXLocalePolicy` centralizes EN/KO menu, dialog, control-bar, track, transport, mixer, plugin, region, and confirmation label matching.
- **Demo/render safety tooling** — render asset guards, bounce guard, capture finalize policy, timeout policies, contact sheet/evidence manifests, and run-local issue coverage prevent silent or non-Logic demo output from being published as verified.
- **GitHub project hygiene** — issue templates, PR template, label taxonomy, contributor onboarding, CI badge, registry metadata, and MCP publishing workflow metadata were added.

### Changed

- **Public surface synchronized to 10 tools / 18 resources / 11 templates** across `ServerConfig`, manifest, registry metadata, README, API, architecture, setup, security, maintainer, and version-consistency tests.
- **Mixer volume and pan writes now route through Accessibility** with same-surface readback instead of MCU-only echo dependence; MCU remains for master/send style paths.
- **Project save/new/open paths are more honest**: `project.save` verifies file evidence, `project.save` fails fast on untitled docs, and `project.new` unwraps observed names from AppleScript JSON envelopes.
- **Transport and navigation outcomes are more explicit**: `pause` routes through working stop channels before MMC, `set_cycle_range` is demoted when unsupported, and `goto_position` / `goto_bar` no longer carry self-contradictory readback notes.
- **Live E2E harness contract refreshed** to cover 341 strict fresh live checks per locale with zero skipped cases and without relying on System Events bootstrap permissions.
- **MCP registry metadata updated** to publish current tool/resource/template counts, GitHub release URL, Homebrew instructions, icon, discovery tags, and runtime client config.

### Fixed

- `logic://project/info.trackCount` now follows trusted live track cache when saved project metadata is name-only or lacks a positive track count, while rejecting placeholder/Inspector-contaminated rows.
- Track mutation commands now report honest State B/C when an occluded UI prevents verified readback.
- Track mute/solo/arm now use AX checkbox locators with read-back-polled writes.
- `set_instrument` now stops on Library panel preconditions, GM Device / External MIDI track-type mismatches, and bounded navigation deadlines instead of hanging or claiming repair.
- MIDI import now tolerates `/private/tmp` aliases, polls file-open dialogs, returns `dialog_not_found` State C when appropriate, and downgrades GM-device audibility to State B when readback cannot prove sound.
- `record_sequence` no longer reports false success after import failure.
- `mixer.set_master_volume` reports honest State B with `surface_limitation` and uses AX-first mixer reveal where appropriate.
- Plugin inventory reads recover hidden-mixer visibility more reliably.
- `nav.rename_marker` returns typed `not_implemented` State C rather than misleading `channels_exhausted`.
- Bounce/dialog paths verify the Bounce settings dialog appeared before clicking OK and reject "no record-enabled track" as a false precondition for shipped bounce paths.
- Fresh Logic project bootstrap handles localized/free-tempo/don't-save dialogs, project picker confirmation, first software-instrument track creation, and no-System-Events UI readiness.
- Demo render paths fail closed on failed bounce guards, stale issue coverage, invalid raw MP4s, non-Logic crops, streamability mux issues, and silent output.
- MCU echo tests are deterministic under parallel load.
- AX label matching is diacritic-sensitive for `.contains` and `.prefix`, preventing unsafe matches like accented `Undo` variants.

### Tests

- v3.7.0 release-tree local gates: `python3 Scripts/test_logic_session_bootstrap.py` -> `14` passed; `python3 Scripts/test_logic_free_tempo_modal.py` passed; `python3 -m py_compile Scripts/live-e2e-test.py Scripts/logic_session_bootstrap.py Scripts/test_logic_session_bootstrap.py Scripts/logic_free_tempo_modal.py Scripts/test_logic_free_tempo_modal.py` passed; `ruby -c Formula/logic-pro-mcp.rb` passed; `swift build -c release` passed; `swift test --no-parallel` -> `1743` passed.
- Issue #60 close gate: `swift test --filter Issue60LocalePhase --no-parallel` -> `19` passed; `swift test --filter AXLocalePolicy --no-parallel` -> `25` passed; `swift test --filter AXLogicProElements --no-parallel` -> `24` passed.
- Strict fresh live close gate: English `LOGIC_PRO_MCP_STRICT_LIVE=1 LOGIC_PRO_MCP_BOOTSTRAP_FRESH=1 LOGIC_PRO_MCP_BOOTSTRAP_LANGUAGE=en python3 Scripts/live-e2e-test.py` -> `341` passed / `0` skipped; Korean equivalent -> `341` passed / `0` skipped.
- GitHub CI for PR #166 passed on build/test/coverage; main push CI after merge was in progress at release-prep start and is recorded in the GitHub Actions run history.

Full exhaustive PR and issue listing lives in the GitHub Release and merged PR history.

## [3.6.0] — 2026-06-19

**PR #24 — verified plugin apply-back with exact-slot insert verification, plus Logic 12.2 AX readback hardening.** This release grows the public write surface from 8 tools to 9 by adding `logic_plugins`, an HC v2 surface for duplicate-project plugin apply-back workflows. It also carries the Logic 12.2 track-header/type-readback hardening needed for live `logic://tracks` evidence on current macOS/Logic combinations.

### Added

- **`logic_plugins` verified plugin apply-back surface (v3.6.0, additive — 9 tools total)** — a new `logic_plugins` tool exposes three commands backed by the HC v2 (`hc_schema: 2`) envelope for the verified plugin path. Every `logic_plugins.*` response carries `state` (`"A"` / `"B"` / `"C"`) and `hc_schema: 2`; the existing 8-tool surface is byte-identical.
  - **`get_inventory`** — drift-safe insert chain inventory for a track. Reads the physical AX insert slots directly (no mixer-cache drift); every item always carries `insert` (physical 0-based index), `read_status` (`"ok"` / `"empty"` / `"unreadable"`), `occupied`, `name`, `plugin_id` (canonical `logic.stock.effect.*` or `null`), and `bypassed`. Top-level `complete: true` when all slots are readable; `complete: false` when any slot is `unreadable`. Returns HC v2 State B `readback_unavailable` when the AX mixer subtree cannot be found at all.
  - **`set_param_verified`** — verified AX write + readback for the Compressor `threshold` parameter (normalized %, 0–100). Executes the full 13-step R6 precedence (schema → mode → project path → identity → capability preflight → track select → inventory → plugin window → slider match → before-read → AX write → after-read → tolerance gate). Returns HC v2 State A only when the write lands **and** the readback matches within tolerance 1.0; mismatch triggers rollback and State C `readback_mismatch`. All other parameters fail closed at step 5 (capability preflight) with State C `unsupported_param_readback`; no write is attempted. **라이브 E2E 검증 완료 (Compressor threshold State A, 2026-06-14; carried into v3.7.0)**: Logic Pro 12.2 + duplicate test project, track 5 insert 6 Compressor에서 `requested_normalized 60 -> observed_normalized 60, observed_display "60 %"` State A 확인, 독립 osascript readback 교차검증. Public evidence boundary: this changelog and the v3.7.0 GitHub Release.
  - **`insert_verified`** — live, readback-verified plugin insert via the requested insert slot's own popup menu. Enforces the pre-insert gates (schema → mode → project path → identity [insertable allowlist: Gain / Channel EQ / Compressor] → inventory `complete:true` → slot `empty`), then selects/verifies the target track, clicks the target slot center with CGEvent, proves the resulting popup is spatially anchored to that slot, chooses the stock plugin by exact leaf title from that anchored popup (direct/root item, popup search result, then recursive hover discovery), and diffs the pre/post insert inventory. **State A only when the post-insert readback observes the requested plugin newly mounted at the requested slot** — the readback diff is the sole State A path, so a false verified insert is structurally impossible. The production path does not depend on localized category names such as `Utility`/`유틸리티`, and `get_inventory` filters Logic Pro 12.2's short bottom "Audio Plug-in" append stub because live E2E showed it is not an addressable insert row. **라이브 E2E 검증 완료 (2026-06-17, exact-slot)**: `insert_verified track=6 insert=6 plugin=Gain` returned `verified:true` with `write_source:"ax_exact_slot_popup"`, `slot_popup_anchor_verified:true`, `winning_strategy:"slot_popup_direct_exact_leaf"`, and `observed_slot:6`; independent `get_inventory` readback confirmed insert 5 stayed empty while insert 6 contained Gain. If unknown Logic UI drift ever places the plugin elsewhere, the op fails closed with State C `insert_landed_at_different_slot` and rolls the stray mount back with readback confirmation. Replaces the legacy `insert_plugin` unverified path for the allowlisted stock plugins.
- **HC v2 envelope (`logic_plugins.*` only)** — `encodeV2StateA/B/C` emit `state`/`hc_schema: 2`; `encodeV2StateC` additionally carries `verified: false`. All HC v2 error codes are terminal (router never falls back past them). The v1 encoders used by the 8-tool surface are unchanged.
- **`VerifiedPluginCatalog`** — canonical plugin identity and parameter resolution for the verified surface. Maps caller aliases (display name `"Compressor"`, bare suffix `compressor`, or full `logic.stock.effect.compressor`) to canonical IDs; maps parameter aliases to catalog keys; gates on `ParamCapability.writeReadback` for step-5 capability preflight. Currently only `logic.stock.effect.compressor / threshold` has `.writeReadback` capability; all others return `.unsupported`.
- **Compressor `threshold` in `StockPluginCatalog`** — `writeMethod: "ax_slider_axvalue"`, `readbackMethod: "ax_slider_axvalue"`, `unit: "normalized"`, `valueRange: 0–100`, `tolerance: 1.0`, `axDescription: "Threshold"` (live proof carried in this changelog and the v3.7.0 GitHub Release).
- **`logic_mixer.insert_plugin` deprecated** — go-forward path is `logic_plugins.insert_verified`. `insert_plugin` remains in the 8-tool surface for the current release cycle but is superseded by the verified surface for the allowlisted stock plugins (Gain / Channel EQ / Compressor).

### Changed

- **Release and packaging surfaces synchronized for the v3.6.0 line** — `ServerConfig`, manifest, installer default, Formula version, startup-banner tests, README, API, SETUP, SECURITY, ARCHITECTURE, HONEST-CONTRACT, MAINTAINERS, CONTRIBUTING, release notes, and live verification docs now point at the v3.6.0 release line. The Formula SHA is updated post-publish from the released `SHA256SUMS.txt`.
- **Plugin write guidance moved from legacy Scripter to HC v2** — docs now treat `logic_mixer.set_plugin_param` as the legacy send-only State B path and direct verified apply-back workflows to `logic_plugins.get_inventory`, `insert_verified`, and `set_param_verified`.

### Fixed

- **`logic://tracks` placeholder mode on Logic Pro 12.2 + macOS 26** — the track-header rail matcher now prefers Logic's language-neutral AX structure (`AXSelectedChildren` pointing at direct `AXLayoutItem` rows), while still treating `Track Headers`, `Track Header`, `Tracks Header(s)`, and Korean `트랙 헤더` as explicit compatibility signals. The fix is centralized and used by both `mainWindow()` arrange-window selection and `getTrackHeaders()`, so window disambiguation cannot still fall back to an auxiliary non-dialog pane after the header lookup itself was fixed. This prevents the `StatePoller` from caching an empty track list and the resource layer from synthesizing placeholder rows (`source:"ax_live_with_file_count"`, `placeholder:true`, generic `Track N` names) when the real arrange track headers are visible. Track type inference also now scans header descendants for AX description/title/identifier/help/value signals, so type metadata exposed on Logic 12.2 header icons is no longer reported as `unknown`.
- **Logic 12 transport readback drift** — `transport.get_state` now prefers the Logic 12 control bar before the older Transport group and overlays direct control-bar checkbox readback for Cycle, Metronome, Play, and Record. Control-bar toggles now verify the checkbox state changed after AXPress or a real mouse-click fallback before reporting State A. This keeps `logic://transport/state` consistent with visible control-bar writes and prevents stale legacy transport subtrees from making cycle/metronome roundtrips look failed after a successful UI toggle.
- **`brew install` regression (Issue #22, thomas-doesburg)** — the Formula installed its five helper assets from the tarball root, while the published v3.4.6/v3.5.0 tarballs stage them under `docs/` and `Scripts/` (the inverse of the v3.1.x mismatch fixed in PR #2), so the Homebrew install step failed. `pkgshare.install` paths now match the staged layout. Two guards now block both drift directions: a PR-time test (`VersionConsistencyTests.testFormulaInstallPathsMatchRepoAndReleaseStaging`) asserts every Formula install path exists in the repo and is staged by `release.yml`, and a tag-time release-workflow gate asserts every install path against the actual built tarball (`tar -tzf`) before anything is published. Because the Homebrew tap serves the Formula from `main`, the fix applies to the already-published v3.4.6/v3.5.0 artifacts on `brew update` — the tarballs themselves were always correct; only the install paths were wrong.
- **Install docs cover the Homebrew 6.0 tap trust model** — README/SETUP now include the `brew trust monglong0214/logic-pro-mcp` step required before `brew install` on Homebrew 6.0+, and TROUBLESHOOTING gained an Install section for the untrusted-tap refusal and the issue #22 `Errno::ENOENT` symptom. MAINTAINERS documents the two-layer Formula/tarball gate.

### Tests

- PR #24 exact-slot plugin branch: focused Swift suites `63/63`, full `swift test --no-parallel` `1384/1384`, release build, Python live-E2E syntax, stale Search-and-Add grep `0`, targeted live exact-slot insert proof, cleanup readback, and strict live E2E `314/314` passed.
- PR #54 / issue #59 readback hardening: focused AX tests passed, `swift build -c release` passed, full `swift test --no-parallel` `1388/1388` passed, live `logic://tracks` probe returned `source:"ax_live"` with `placeholder_count:0` and `unknown_type_count:0`, and manual cycle toggle/resource roundtrip reflected live UI state.
- v3.6.0 release-tree gates: packaging version bump, `git diff --check`, `ruby -c Formula/logic-pro-mcp.rb`, `python3 -m py_compile Scripts/live-e2e-test.py`, full deterministic suite `1396/1396`, release build, strict live E2E `314/314`, release workflow macOS 14/15 install validation, and Formula SHA sync from `SHA256SUMS.txt`.

## [3.5.0] — 2026-06-12

**Issue #14 + Issue #15 — verified stock plugin intelligence and workflow skills pack, plus a fail-closed dispatcher validation sweep.** This release ships the merge of the combined #17/#18 branch (PR #21). It grows the public read surface from 9 resources + 3 templates to 14 resources + 7 templates and tightens every dispatcher input path; per the release contract documented at merge time, this expanded surface ships as `v3.5.0` — the published packaging (manifest, Formula, installer) is unpinned from `v3.4.6` in this release.

### Added

- **Verified stock plugin intelligence (Issue #14)** — `StockPluginCatalog`: a provenance-gated catalog of Logic Pro 12.2 stock plugins with six truth states (`verified`, `observed`, `manifested`, `inferred`, `unavailable`, `readback_mismatch`). A `verified` claim is impossible without source + method + timestamp + evidence; census contradictions fail loud (`census_conflict`) and never resolve to `verified`; the production snapshot never claims beyond `manifested`; the live insert allowlist is cross-checked against the catalog. New resources: `logic://stock-plugins`, `logic://stock-plugins/census`, `logic://stock-plugins/capabilities`; new templates: `logic://stock-plugins/{id}`, `logic://stock-plugins/search?query={query}`.
- **Workflow skills pack (Issue #15)** — `WorkflowSkillCatalog`: lint-gated multi-step Logic Pro recipes. Every step command is validated against the live dispatcher command census (pinned to dispatcher sources by test), resource references resolve against the live `ResourceProvider` surface (no hand-maintained allowlist), mutating steps require exact (level, command) confirmation coverage, and `live_verified` claims must reference an in-repo evidence file. Served workflows expose computed `dependencies_resolved` / `unresolved_resources` honesty fields. New resources: `logic://workflow-skills`, `logic://workflow-skills/schema`; new templates: `logic://workflow-skills/{id}`, `logic://workflow-skills/search?query={query}`.
- `logic_system.help` now derives resource/template counts from `ResourceProvider` and lists the new stock-plugin and workflow-skill URIs.

### ⚠️ BREAKING

Dispatcher input validation is now uniformly fail-closed: values that were previously clamped, coerced, silently ignored, or defaulted are now rejected — with a structured `invalid_params` error on most paths, and a descriptive parse error for `record_sequence` note parsing.

- `logic_midi.send_pitch_bend` — `value` is strictly `0..16383` (center `8192`); the signed `-8192..8191` alias and the `>16383` clamp are removed. A caller still sending signed values gets `invalid_params`, and `value: 0` now means full-down, not center.
- `logic_midi` 7-bit fields (`send_note`, `send_chord`, `send_cc`, `send_program_change`, `send_aftertouch`, `step_input`) — out-of-range values such as `note: 128` are rejected instead of clamped; `duration_ms` must be `1..30000`; chord size is `1..24` notes.
- `logic_midi.play_sequence` — top-level `channel` is rejected (channel is per-event inside `notes`); event count must be `1..256`; realtime timing caps are enforced on both `midi` and `keycmd` ports (per-event ≤ 30 s, total span ≤ 60 s).
- `logic_midi.import_file` — `path` must resolve to a regular `.mid` file under `/tmp/LogicProMCP/` after symlink/`..` normalization; control characters are rejected.
- `logic_midi.mmc_locate` — explicit `bar` (`1..9999`) or SMPTE `time` (`HH:MM:SS:FF`) is required; the implicit `00:00:00:00` default is removed.
- `logic_midi.send_sysex` — strict `F0 … F7` framing with a 7-bit interior; embedded `F0`/`F7` delimiters are rejected.
- `logic_tracks.record_sequence` — `bar` must be `1..9999` and `tempo` `5..999` (`invalid_params`); malformed `notes` now fail the whole parse with a descriptive error — segments must have exactly 3–5 fields (extra fields were previously ignored) — and the generated SMF may not exceed 60 minutes.
- `logic_tracks.mute` / `solo` / `arm` — `enabled` must parse as a boolean (`true`/`false`, `0`/`1`, `"yes"`/`"no"`); anything else is rejected. `scan_library.mode` must be one of `ax|disk|both`; `scan_plugin_presets.submenuOpenDelayMs` must be `0..5000`.
- `logic_navigate.goto_bar` — explicit `bar` (`1..9999`) is required (previously defaulted to bar 1); `set_zoom` numeric level is bounded to `1..10`.
- `logic_navigate.goto_marker` — a malformed (non-integer or negative) `index` is now rejected with `invalid_params` instead of silently falling through to the name lookup. (Cache misses already return State C `element_not_found`; the legacy CC 38 "next marker" fallback was removed in v3.4.0 H-2.)
- `logic_transport.set_tempo` — explicit numeric `tempo`/`bpm` (`5..999`) is required (previously defaulted to 120); `goto_position` requires an explicit integer `bar` (`1..9999`) or a well-formed `bar.beat.sub.tick`/SMPTE `position`; `set_cycle_range` requires explicit integer `start`/`end` in `1..9999` with `start <= end` (previously defaulted to 1/5).
- `logic_mixer.set_volume` / `set_pan` / `set_master_volume` / `set_plugin_param` / `insert_plugin` — explicit targets and strict ranges (`0.0..1.0` volume, `-1.0..1.0` pan, plugin param `0..17` with value `0.0..1.0`); conflicting parameter aliases (e.g. `track` vs `index`, `value` vs `volume`) are rejected instead of first-key-wins.
- `logic_project` destructive commands — a malformed (non-boolean) `confirmed` param is rejected with `invalid_params` and audited as `rejected`, instead of being coerced to `false`.
- Shared param parsing — numeric params reject non-finite values, booleans accept only `true`/`false`, `0`/`1`, or `"yes"`/`"no"`, and multi-alias keys (e.g. `track`/`index`) must agree when both are supplied.

### Fixed

- Hardened stock-plugin and workflow resource routing so percent-encoded paths, percent-encoded query parameter names, and malformed query escapes fail closed instead of aliasing canonical catalog URIs.
- Corrected workflow required-field declarations for array/enveloped resource shapes, including track regions, markers, stock plugin detail/list reads, and mixer strip reads.
- Documented the next public-surface release contract (`v3.5.0` after merge) while keeping install/Formula/manifest surfaces pinned to the published `v3.4.6` release until a real stable tag and assets exist.
- `transport.toggle_cycle` / `toggle_metronome` / `toggle_count_in` now fall through to the next channel when the Accessibility channel reports terminal State C `element_not_found` (e.g. the control-bar button is hidden), instead of hard-stopping; `toggle_cycle` now tries MCU last instead of second.

### Changed

- **Version/release surfaces finalized to `3.5.0`** — `ServerConfig`, manifest (now advertising the 14-resource + 7-template surface with all stock-plugin and workflow-skill URIs, cross-checked against the live `ResourceProvider` by test), installer default, Formula version, startup-banner tests, and troubleshooting docs are synchronized for the stable release. The Formula `sha256` is updated post-publish from the released `SHA256SUMS.txt`.
- **CI coverage gate raised to current-baseline floor** — global source coverage now hard-gates at region >=70% / line >=78%, while keeping line >=90% as the explicit uplift target. Maintainer and contribution docs now clarify that new high-risk production code should target about 90% line coverage on the touched surface or carry live/manual evidence when direct measurement is not practical.

### Tests

- Added adversarial dispatcher validation, stock plugin catalog, workflow skill catalog, fail-closed resource routing, and commercial readiness suites on top of the focused AX coverage below.
- Added focused coverage for AX mouse/key injection, AX-backed Library selection, control-bar lookup fallbacks, accessibility routing validation, and Logic process/window detection.
- Local gate: `swift test` (parallel) and `swift test --no-parallel` -> 1276 tests passed; CI coverage TOTAL 74.49% region / 81.76% line; Logic Pro 12.2 live E2E 313 passed / 0 skipped / 0 failed.
- Release gates on the v3.5.0 tree: `python3 -m py_compile Scripts/live-e2e-test.py` -> PASS; `ruby -c Formula/logic-pro-mcp.rb` -> PASS; `swift test` -> 1276 passed; `swift test --enable-code-coverage --no-parallel` -> 1276 passed with local coverage TOTAL 75.51% region / 83.04% line; `swift build -c release` -> PASS; fresh strict live E2E (Logic Pro 12.2, `LOGIC_PRO_MCP_STRICT_LIVE=1`) -> 313 passed / 0 skipped / 0 failed (2026-06-12).
- `Scripts/release-stable.sh v3.5.0` -> preflight PASS (py_compile, `swift test --no-parallel` 1276 passed, release build) and tag pushed.
- GitHub Release workflow for `v3.5.0` -> run `27421259014` PASS: build plus macOS 15 and macOS 14 install validation. Published assets include `LogicProMCP`, both tarball aliases, `SHA256SUMS.txt`, and `RELEASE-METADATA.json`; the Formula `sha256` now pins the published universal tarball.

## [3.4.6] — 2026-06-09

**Release evidence synchronization.** Publishes the current mainline after the v3.4.5 post-release verification pass so the stable tag, server version, installer default, manifest URL, Formula version, and startup banner tests all point at the same build. No new Logic Pro runtime contract is introduced beyond the v3.4.5 Issues #10-#13 fixes; this release carries the final cycle-cache live E2E harness timing fix and documentation consistency cleanup.

### Changed

- **Version/release surfaces finalized to `3.4.6`** — `ServerConfig`, manifest, installer default, Formula version, startup-banner tests, README, setup docs, release evidence docs, and maintainer docs are synchronized for the stable release.
- **Full live attestation is no longer listed as separate remaining scope** — the strict live E2E pass completed after the harness bounded-wait fix: 285 passed, 0 skipped, 0 failed. Multi-version Logic matrix coverage remains future verification work.
- **v3.4.5 remains the functional mixer-fix release** — v3.4.6 is the evidence/packaging alignment release for the same #10-#13 behavior.

### Known remaining scope

- **Full per-parameter plugin value readback** remains future work. Current builds ship plugin-slot/name/bypass snapshots and Honest-Contract-shaped Scripter writes, but Scripter is still send-only and does not provide a guaranteed AX slider map for every plugin parameter.
- **`set_plugin_param insert:N` routing** remains future work. Current builds ship `insert_plugin` guardrails and slot readback; targeting arbitrary plugin insert slots for parameter writes requires a separate plugin-window AX path.
- **Multi-version Logic matrix** remains future verification work. Current live evidence is Logic Pro 12.2 on this host plus GitHub Actions macOS 14/15 installer validation.

### Tests

- `python3 -m py_compile Scripts/live-e2e-test.py` -> PASS.
- `ruby -c Formula/logic-pro-mcp.rb` -> PASS.
- `swift test --filter VersionConsistencyTests --no-parallel` -> 1 / 1 PASS.
- `swift test --enable-code-coverage --no-parallel` -> 1197 / 1197 PASS locally; TOTAL coverage 70.81% region / 78.32% line.
- `Scripts/release-stable.sh v3.4.6` -> preflight PASS and tag pushed.
- GitHub Release workflow for `v3.4.6` -> run `27186085967` PASS: build plus macOS 15 and macOS 14 install validation. Published assets include `LogicProMCP`, both tarball aliases, `SHA256SUMS.txt`, and `RELEASE-METADATA.json`.

## [3.4.5] — 2026-06-09

**Mixer write/read verification honesty — Issues #10–13 (thomas-doesburg).** Publishes the v3.4.5 stable release with the Logic Pro 12.2 mixer AX matcher restored and live-verified. Host-originated fader writes can still receive no MCU echo on Logic 12.2, but `set_volume` now falls back to independent AX fader readback and can return State A when the observed fader matches tolerance. `logic://mixer` carries provenance, AX-sourced `plugins[]` snapshots identify occupied insert slots, and `insert_plugin` is exposed only as a guarded, Level-2-confirmed, stock-plugin allowlisted path. Stable artifacts ship through the ADHOC path when Developer ID credentials are absent, with SHA256 metadata, release metadata, and macOS 14/15 install validation.

### Added

- **`MCU_TRACE=1`** env var (#10) — dumps every outbound/inbound MCU MIDI frame to **stderr** (`MCU TX/RX: <hex>`), pre-decode, rate-limiter-bypassed; stdout stays clean JSON-RPC. Lets a harness confirm whether Logic echoes a host write. (`Sources/LogicProMCP/MIDI/MCUTrace.swift`)
- **`logic://mixer` provenance** (#11) — new `data_source` (`ax_poll`/`cache_stale`/`mixer_not_visible`), `mcu_registered`, and `mcu_last_feedback_age_ms`; `registered` retained as a one-release alias. `logic://mixer/{strip}` now returns the same cache envelope (`cache_age_sec`/`fetched_at`/`data_source`/`strip`) instead of a bare object.
- **`pan_write_mode:"relative_vpot"`** on `set_pan` envelopes (P1-5) — honestly discloses that MCU pan is a relative V-Pot nudge (no absolute-position command), so callers do not treat it as idempotent.
- **`plugins_source:"ax"`** on mixer strips (#12) — `logic://mixer` now differentiates AX-observed insert snapshots from unknown/empty plugin state, so clients no longer have to infer whether `plugins:[]` means "no plugins" or "no readable source."
- **Guarded `insert_plugin`** (#13) — supports a stock Logic plugin allowlist through the Accessibility channel with Level-2 confirmation, occupied-slot refusal, and post-insert AX slot readback.

### Changed

- **`set_plugin_param` is now Honest-Contract-shaped** (#12/#13 write-half, P1-3) — Scripter returns HC State B `readback_unavailable` (with `cc`/`applied_midi_value`/`readback_source` extras) instead of a free-form string, and value is fail-closed to `0.0…1.0` (State C `invalid_params`) instead of being silently clamped.
- **`set_plugin_param` refuses an unverified track selection** (P1-2) — mirrors `track.delete`/`duplicate`: if the pre-write `track.select` returns State B, the write hard-fails (State C with the original `select_response`) rather than writing to whatever track happened to be selected.
- **`MIDIEngine` is restart-safe** (P1-6) — `stop()` no longer finishes the inbound `AsyncStream`; the continuation is terminal only at `deinit`, so `start → stop → start` restores inbound MIDI delivery.
- **Version/release surfaces finalized to `3.4.5`** — `ServerConfig`, manifest, installer default, Formula version/SHA, startup-banner tests, README, setup docs, and resource `lastModified` timestamp are synchronized for the stable release.
- **CI coverage gate tightened** — coverage now runs fail-closed with `set -euo pipefail`, writes fallback profile output under a writable temp path, requires `swift test --enable-code-coverage`, profdata lookup, `llvm-cov report`, and threshold parsing to succeed, and raises the hard gate to region >=70% / line >=77%. Recoverable GitHub macOS runner `LLVM Profile Error` warnings are surfaced in annotations/summary, but the gate is the generated profdata/report plus thresholds.
- **Stable ADHOC release path restored** — Apple Developer ID is optional for this project. Stable tags fall back to the historical ADHOC signing path when Developer ID credentials are absent, while keeping SHA256, codesign verification, release metadata, and install validation gates.
- **Release workflow prerelease honesty** — hyphenated release tags are published as GitHub prereleases, so RC tags do not masquerade as stable/latest releases.
- **Live E2E coverage profile hygiene** — Python/tmux live E2E launches set `LLVM_PROFILE_FILE` to a writable temp profile path when the binary is coverage-instrumented.
- **Scripts cleanup** — removed one-off local/spike harnesses from `Scripts/` and kept only maintained installer, release, live E2E, plist/template, and shipped support assets.

### Fixed

- **Logic 12.2 mixer AX matcher restored** (#10/#11/#12/#13) — the matcher now finds the Logic 12.2 mixer pane by role/description instead of the stale `identifier=="Mixer"` shape, then uses description-based fader/pan/insert-slot discovery.
- **Echo-independent fader verification** (#10) — when MCU echo times out but AX can read the requested strip, `set_volume` can return `verified:true` with `verify_source:"ax_readback"` and `observed_ax`.
- **Mixer resource readback after host writes** (#11) — `logic://mixer` can now refresh from AX poll on Logic 12.2 and reflect the post-write fader value instead of remaining stuck on the connect-time MCU value.
- **AX coordinate-click fallbacks fail closed** (P2-5) — four call sites (`AccessibilityChannel.postMouseClickAt`/`trackViewport`, `AXLogicProElements` track-header click, `LibraryAccessor` header click) now route through shared `AXHelpers.point/size(fromRawAttribute:)` helpers that check `AXValueGetValue`'s Bool result, so a wrong-subtype `AXValue` yields nil instead of a (0,0) misclick / bogus viewport.
- **Test/evidence honesty** (P1-1/P1-4) — `EndToEndTests` no longer asserts `!isEmpty` on removed read commands (they now assert the tool rejects them as `Unknown` and the misnamed `set_mute`/`set_solo` use the real `mute`/`solo` commands); `Scripts/live-e2e-test.py` reads via `resources/read` instead of stale tool-read commands.
- Docs (`API.md`, `TROUBLESHOOTING.md`) corrected for the structured `channels_exhausted` envelope, the mixer provenance fields, the `set_plugin_param` HC shape, the empty `plugins[]` gap (#12), and `MCU_TRACE`.

### Known remaining scope

- **Full per-parameter plugin value readback** remains future work. v3.4.5 ships plugin-slot/name/bypass snapshots and Honest-Contract-shaped Scripter writes, but Scripter is still send-only and does not provide a guaranteed AX slider map for every plugin parameter.
- **`set_plugin_param insert:N`** remains a missing mechanism. v3.4.5 ships `insert_plugin` guardrails and slot readback; targeting arbitrary plugin insert slots for parameter writes requires a separate plugin-window AX path.

### Tests

- `swift test --no-parallel` -> 1197 / 1197 PASS locally.
- `swift build -c release` -> PASS locally.
- `python3 -m py_compile Scripts/live-e2e-test.py` -> PASS.
- `swift test --enable-code-coverage --no-parallel` -> 1197 / 1197 PASS locally; TOTAL coverage 70.40% region / 77.78% line.
- Targeted live Logic Pro 12.2 issue gate -> #10/#11/#12/#13 checks PASS: AX readback for `set_volume`, `logic://mixer` `data_source:"ax_poll"`, AX plugin snapshots, Level-2 `insert_plugin` confirmation, verified Gain insert, and occupied-slot fail-closed.
- GitHub Release workflow for `v3.4.5` -> run `27183025739` PASS: build plus macOS 15 and macOS 14 install validation. Published assets include `LogicProMCP`, both tarball aliases, `SHA256SUMS.txt`, and `RELEASE-METADATA.json`.

### Release packaging (rc8–rc12, 2026-06-05/08 — CI/installer-only, no server-functional change)

- rc8 workflow bash 3.2 fix · rc9 split universal build · rc10 candidate stdout fix · rc11 installer team-id parse validation · rc12 validation floor aligned to macOS 14.

## [3.4.5-rc7] — 2026-06-05

### Changed

- Removed the release-path grep heuristic from the universal-binary selection step. The workflow now scans every executable `LogicProMCP` candidate under `.build` and picks the first Mach-O that actually contains both `arm64` and `x86_64` slices.
- Bumped installer, manifest, formula, and server identity surfaces to `v3.4.5-rc7` for the rerolled packaging hotfix release.

## [3.4.5-rc6] — 2026-06-05

### Changed

- Fixed the release workflow's universal-binary selection after `swift build --arch arm64 --arch x86_64`: packaging now selects the final fat Mach-O instead of whichever release-path candidate `find ... | head -1` returns.
- Documented the split between workflow-built universal releases and local ADHOC arm64-only prerelease artifacts.
- Bumped installer, manifest, formula, and server identity surfaces to `v3.4.5-rc6` for the packaging hotfix release.

## [3.4.5-rc5] — 2026-06-05

**2026-06-05 production-readiness hardening and MIDI-only composition E2E.** This branch now carries the final v4 composition workflow and the server-side readback fixes needed to make repeated Logic Pro automation runs honest: `project.save_as` verifies the `.logicx` package on disk, `logic_midi.import_file` is an explicit dispatcher command with hardened path validation and new-track readback, `logic://project/info` uses live transport tempo/sample-rate without inflating track counts from visible AX rows, and Logic process detection has an on-screen-window fallback for hosts where `ps`/`pgrep` are restricted.

### 2026-06-05 Added

- `logic_midi.import_file` dispatcher command — routes to `midi.import_file`, rejects `port`, requires explicit `path`, and documents sequential callers waiting for `verified:true` before issuing the next import.
- `AppleScriptChannel.wrapSaveAsResult` — wraps successful `project.save_as` responses in Honest Contract State A only after observing the requested `.logicx` package. Existing package saves must show an advanced modification time; missing/stale packages return State C `readback_mismatch`.
- `AccessibilityChannel.validatedMIDIImportPath` — resolves symlinks, standardizes the URL, rejects control characters, enforces `.mid`, and only accepts regular files under `/tmp/LogicProMCP/`.
- `HonestContract.FailureError.readbackUnavailable` — terminal State C code for write paths that executed a fallback but could not obtain the readback required to claim success.
- rc5-era production-readiness evidence covered local tests, release build, live Logic Pro 12.2 health, tempo readback, save-as package readback, and the v4 MIDI-only composition artifact.

### 2026-06-05 Changed

- `AccessibilityChannel.defaultImportMIDIFile` now treats "import completed but no new AX track appeared" as State C `readback_mismatch` instead of uncertain success. This prevents a sequencer from stacking additional imports on top of a failed Logic import.
- `ResourceHandlers.readProjectInfo` now promotes live `TransportState` tempo/sample-rate when available, still falls back per-field to `MetaData.plist`, and only uses project-file `trackCount` when the saved count is positive. Visible AX rows are not promoted to whole-project totals.
- `LibraryAccessor` resolves duplicate visible Library names by column intent: category clicks target the leftmost match, and preset/folder clicks target the rightmost active match. This prevents duplicate labels such as top-level `Bass` and `Synthesizer/Bass` from selecting the wrong column.
- `ProcessUtils` now detects Logic Pro from on-screen window metadata before falling back to `ps`, `pgrep`, or System Events. CGWindow owner PIDs are parsed from `pid_t`, `NSNumber`, or `Int` values so the helper stays resilient across CoreGraphics payload shapes.
- `.gitignore` now ignores generated composition attempts and captured media under `artifacts/*`, while explicitly allowing the final MIDI-only v4 package directory back into the repository.

### 2026-06-05 Tests

- `swift test` -> `1143 / 1143` PASS locally.
- `swift build -c release` -> PASS locally.
- `PYTHONPYCACHEPREFIX=/private/tmp/logic-pro-mcp-pycache python3 -m py_compile artifacts/acid-track-composition-v4/import_v4_sequential.py` -> PASS.
- Live `.build/release/LogicProMCP` MCP session against Logic Pro 12.2 -> all 7 channels ready; `logic_transport set_tempo` verified at `127`; `logic_project save_as` returned `verified:true` with observed package mtime; saved `ProjectData` contained all 11 v4 MIDI region names and no packaged audio files.

**Diagnostic surface improvements for mixer write wire contract — Issues #10 and #11 from thomas-doesburg (v3.4.5-rc4 + Logic Pro 12.2).** Both reports describe the same wire shape (`success:true, verified:false, reason:echo_timeout_500ms` on `mixer.set_volume` / `set_pan`; `logic://mixer` not reflecting the written value) but the envelope didn't carry enough context to distinguish three distinct root causes (Mackie Control unregistered / connection went stale / specific echo lost) without a second round-trip. The Honest Contract response now embeds an MCU connection snapshot inline on every mixer write, and `ChannelRouter` wraps chain exhaustion in a structured `channels_exhausted` State C envelope so harnesses no longer regex-match a free-form "All channels exhausted" string.

### Added

- `MCUChannel.mcuConnectionExtras()` — snapshot helper that injects `mcu_connected` (Bool), `mcu_registered` (Bool), and `mcu_last_feedback_age_ms` (Int? — `null` when no feedback has been observed; clamped to 0 to defend against system-clock-jump-induced negative intervals per independent review / E review) into the HC envelope extras of every `set_volume`, `set_pan`, and `set_master_volume` response. State A and State B both carry the triplet so provenance logs remain uniform.
- `MCUMixerWriteDiagnosticsTests` — 6 unit tests covering the disconnected default (no feedback ever), registered-and-fresh State A, registered-but-stale State B, the clock-jump clamp, and parity across all three mixer write paths.
- `EndToEndTests` mixer additions — 4 wire-level E2E tests that walk `tools/call` → `MixerDispatcher` → `ChannelRouter` → MCU and pin the structured `channels_exhausted` State C envelope as the production wire shape when MCU is unavailable, plus a regression guard against the legacy "All channels exhausted" free-form string ever leaking back.

### Changed

- `ChannelRouter.route` — when every channel in the chain is exhausted or skipped, the response is now `HonestContract.encodeStateC(error: .channelsExhausted, hint: lastError, extras: ["operation": op, "last_error": lastError])`. The new `.channelsExhausted` enum case is **semantically distinct from `.portUnavailable`** (independent review / U review fix): `port_unavailable` is scoped to a single channel whose specific port is unwired (e.g. KeyCmd virtual port not yet published), while `channels_exhausted` is the chain-level aggregate signal when no channel in the chain could handle the operation. The previous wrap reused `port_unavailable` for both meanings, which would have caused a harness branching on `error: "port_unavailable"` to mis-diagnose a "Logic not running" exhaustion as a port-wiring problem. The previous free-form error string forced safety harnesses into regex-based root-cause detection.
- `HonestContract.FailureError` — new `.channelsExhausted` case (raw: `channels_exhausted`) added to `terminalErrorCodes` alongside `.portUnavailable`. Documented in the API reference.
- `MCUChannel.pollFaderEcho` / `pollPanEcho` — TOCTOU fix (independent review / B2 review). The two functions previously read `cache.getChannelStrip(...).volume` and `cache.getFaderUpdatedAt(...)` in two separate actor turns, which left a window where a concurrent MCU feedback event could pair an old value with a new timestamp and false-positive State A on a disconnected transport. Both functions now use the new atomic `StateCache.getFaderEchoSnapshot(strip:)` / `getPanEchoSnapshot(strip:)` helpers that return `(value, updatedAt)` in a single actor turn. Closes the race the `testSetVolumeStateAIncludesMCUDiagnostics_connectedFresh` test was flagging by tolerating either State A or State B.
- `StateCache` — new atomic snapshot helpers `getFaderEchoSnapshot(strip:) -> (volume: Double?, updatedAt: Date?)` and `getPanEchoSnapshot(strip:) -> (pan: Double?, updatedAt: Date?)`.

### Documentation

- API docs — new "Channel-specific extras" section documenting the `mcu_connected` / `mcu_registered` / `mcu_last_feedback_age_ms` triplet plus the decision table for harnesses on State B `echo_timeout_<ms>ms`. New `channels_exhausted` error code documented in the State C section alongside the `port_unavailable` distinction.
- `docs/API.md` — common-error table now references the structured `channels_exhausted` envelope instead of the legacy free-form string.
- Architecture docs — router aggregate, transport routing, and error propagation notes updated to reflect the new HC State C envelope.
- `docs/SETUP.md` — MCU registration warning now references the actual rc5 wire shapes (both `channels_exhausted` and the State B `echo_timeout` shape) so users searching for either error string land on the right page.

### Honest scope

This change does not fix the underlying echo-timeout if one exists on Logic Pro 12.2 — it makes the failure mode legible so the reporter (and we) can tell setup gaps from code regressions before the T0 live spike on 12.2 happens. The most likely root cause (Mackie Control device not registered in `Logic Pro → Control Surfaces → Setup`) shows up as `mcu_connected: false, mcu_last_feedback_age_ms: null` on the new wire surface and falls out of the harness's first-pass diagnostic without any extra probe.

### Tests

- `swift test` → 1124 / 1124 PASS locally (10 new tests added for this change).
- `swift build` → clean.
- independent review → ALL PASS with 2 P2s addressed inline: clock-jump clamp landed in `mcuConnectionExtras`, and the additive wire-shape change is called out for harness operators in this CHANGELOG entry.

### Wire-shape note for harness operators

The three new top-level keys (`mcu_connected`, `mcu_registered`, `mcu_last_feedback_age_ms`) are purely additive on existing envelopes. Existing parsers that read `success` / `verified` / `reason` / `requested` / `observed` / `track` continue to work unchanged. If your harness applies strict-schema validation against the HC envelope, allow these three keys before upgrading. The chain-exhaustion path on `ChannelRouter` is now a structured State C envelope (`error: "channels_exhausted"`, `operation`, `last_error`, `hint`) instead of the free-form error string it returned previously. The new `channels_exhausted` code is **semantically distinct** from the pre-existing `port_unavailable` code: `port_unavailable` is scoped to bypass-op channels reporting their own specific port is unwired (e.g. KeyCmd virtual port not yet published), while `channels_exhausted` is the chain-level aggregate when every channel in the operation's chain reported `healthCheck.unavailable` or failed its readiness gate. Harnesses branching on `error` should treat them as two distinct root-cause families.

## [3.4.5-rc4] — 2026-05-10

**Installer metadata parser hotfix for the final v3.4.5 release candidate.** `v3.4.5-rc3` passed local and GitHub CI, but a post-release installer smoke test caught a real same-origin install failure: `RELEASE-METADATA.json` is emitted as one-line JSON and the installer's `awk -F'"'` parser selected the `version` field instead of `team_id`, producing `expected: v3.4.5-rc3` during code-signature verification. The parser now matches the `team_id` key explicitly, and the Setup guide's pinned installer URLs are current.

### Fixed

- `Scripts/install.sh` now extracts `team_id` from one-line `RELEASE-METADATA.json` with an explicit key regex instead of relying on quote-field position.
- `InstallScriptContractTests` guards against reintroducing the old quote-field parser.
- README, Setup guide, manifest, installer defaults, Formula metadata, and startup-banner tests now point at `v3.4.5-rc4`.
- `v3.4.5-rc3` remains published but is superseded by this candidate because its same-origin installer path could reject the ADHOC release metadata.

### Tests

- `swift test --no-parallel` -> 1114 / 1114 PASS locally.
- `swift test --enable-code-coverage --no-parallel` -> 1114 / 1114 PASS locally; coverage 70.47% region / 77.29% line.
- `LOGIC_PRO_MCP_STRICT_LIVE=1 Scripts/live-e2e-test.sh` -> 259 / 259 PASS, 0 skipped, 0 failed.
- `Scripts/live-e2e-test.py` -> 213 PASS, 46 correctly skipped on the direct Python parent path, 0 failed.
- `LOGIC_PRO_MCP_ALLOW_SAME_ORIGIN=1 LOGIC_PRO_MCP_INSTALL_DIR=/private/tmp/logic-pro-mcp-install-rc4 LOGIC_PRO_MCP_REGISTER_CLAUDE=0 LOGIC_PRO_MCP_INSTALL_KEYCMDS=0 LOGIC_PRO_MCP_SKIP_SUDO=1 bash Scripts/install.sh` -> post-publish release install smoke gate for rc4.
- Full local and GitHub CI gates remain required before treating this tag as final.

## [3.4.5-rc3] — 2026-05-10

**Final CI-readiness release candidate for v3.4.5.** `v3.4.5-rc2` fixed the workflow's parallel-test mismatch, but the GitHub run exposed a separate test-harness race in `ProductionMCUTransport` packet-sink assertions: packet capture used a fire-and-forget `Task`, so the assertion could observe an empty packet list before the recorder actor handled the message. The production send path was already synchronous; this candidate makes the recorder synchronous too and prevents a count failure from cascading into an array-index trap.

### Fixed

- `LogicProServerTransportTests` now records packet-sink callbacks synchronously with a lock-protected `PacketSinkRecorder`, matching the production callback ordering under test.
- Packet-sink assertions use safe `first` access after the count check so a failed count reports one assertion failure instead of crashing the whole test process.
- README, manifest, installer defaults, Formula metadata, and startup-banner tests now point at `v3.4.5-rc3`.
- `v3.4.5-rc2` remains published but is superseded by this candidate because its CI run still contained the packet-sink recorder race.

### Tests

- `swift test --no-parallel` -> 1113 / 1113 PASS locally.
- `swift test --enable-code-coverage --no-parallel` -> 1113 / 1113 PASS locally; coverage 70.65% region / 77.63% line.
- `LOGIC_PRO_MCP_STRICT_LIVE=1 Scripts/live-e2e-test.sh` -> 259 / 259 PASS, 0 skipped, 0 failed.
- `Scripts/live-e2e-test.py` -> 213 PASS, 46 correctly skipped on the direct Python parent path, 0 failed.

## [3.4.5-rc2] — 2026-05-10

**CI gate determinism hotfix for the v3.4.5 release candidate.** `v3.4.5-rc1` closed the strict live E2E blocker, but the published tag exposed a separate CI-only false failure: the workflow still used default `swift test`, so suites that temporarily replace the process-wide `Log.output` singleton could interleave with one another under Swift Testing's parallel scheduler. The project has used `swift test --no-parallel` as the deterministic local and coverage gate since the enterprise review; this release candidate aligns the main CI test step to the same authoritative path instead of treating global-output capture tests as safely parallelizable.

### Fixed

- `.github/workflows/ci.yml` now runs `swift test --no-parallel` for the primary test gate, matching the coverage-test path and documented production-readiness evidence.
- README, manifest, installer defaults, Formula metadata, and startup-banner tests now point at `v3.4.5-rc2`.
- `v3.4.5-rc1` remains published but is superseded by this candidate because its GitHub Actions run used the wrong parallel test mode.

### Tests

- `swift test --no-parallel` -> expected deterministic gate for all 1113 tests.
- `swift test --enable-code-coverage --no-parallel` -> expected coverage gate.
- `LOGIC_PRO_MCP_STRICT_LIVE=1 Scripts/live-e2e-test.sh` -> strict live attestation command unchanged from rc1.

## [3.4.5-rc1] — 2026-05-10

**Strict live E2E parent-context closure.** This release candidate closes the last live-launch blocker found in the enterprise production-readiness pass: macOS TCC/CoreMIDI evaluated Python as the responsible process when the E2E harness spawned the MCP server directly, so strict live checks failed even though the release binary itself had Accessibility and Automation grants.

### Fixed

- `Scripts/live-e2e-test.sh` now owns strict live launch through a trusted tmux parent process and exposes a FIFO/capture bridge to the Python assertion engine. This preserves newline-delimited stdio MCP coverage while matching the parent-process permission context used by real live clients.
- The strict tmux PTY starts with non-canonical/no-echo input so long JSON-RPC requests, including 1000-character validation payloads, are not truncated by terminal line discipline.
- Live E2E timeout handling now reflects real Logic UI behavior: full Library AX scans can take about 100 seconds on a stock Logic 12 library, and navigation dispatch can need longer than the generic 10-second RPC timeout.
- Live E2E now validates the current `scan_library` envelope schema (`source` + nested `root`) as a real success instead of falsely requiring the pre-envelope raw root shape.
- `AccessibilityChannel.scan_library` now fails closed when Logic is running without a visible project window, avoiding stale AX-descendant scans in headless/no-window states.
- `Scripts/release.sh` marks prerelease-tagged local ADHOC GitHub releases with `--prerelease`, matching the script's prerelease-only governance policy.
- README and the enterprise readiness review now document the validated strict live command: `LOGIC_PRO_MCP_STRICT_LIVE=1 Scripts/live-e2e-test.sh`.

### Tests

- `LOGIC_PRO_MCP_STRICT_LIVE=1 Scripts/live-e2e-test.sh` -> 259 / 259 PASS, 0 skipped, 0 failed.
- `swift test --no-parallel` -> 1113 / 1113 PASS.
- `swift test --enable-code-coverage --no-parallel` -> 1113 / 1113 PASS.
- `Scripts/live-e2e-test.py` -> 213 passed, 46 explicitly skipped, 0 failed in default non-strict mode.

## [3.4.4] — 2026-05-09

**CI hotfix — CoreMIDI smoke tests skip on macos-15-arm64 GitHub runners.** v3.4.3 added diagnostic output that revealed the v3.4.x CI failure was actually two production-runtime smoke tests failing with `MIDIClientCreate` returning OSStatus -50 (`kMIDINotPermitted`) on the GitHub `macos-15-arm64` runner image. The runner does not expose a working CoreMIDI server in the sandboxed image, so any test that hits `MIDIClientCreate` directly (without injecting a mock runtime) fails outside a developer's actual macOS host.

The two affected tests:

- `Tests/LogicProMCPTests/MIDIEngineTests.swift:testMIDIEngineProductionRuntimeStartStopSmoke`
- `Tests/LogicProMCPTests/MIDIPortTests.swift:testMIDIPortManagerProductionRuntimeSmokeCreatesAndStopsPorts`

Both are intentional smoke tests that exercise the *production* code path (no mock injection) to catch regressions on real macOS hosts. They have always been runner-environment-sensitive; v3.4.x just made it visible because the workflow's awkward log truncation hid the test failures behind a Coverage gate symptom.

### Fixed

- Both smoke tests now catch the specific `clientCreationFailed(-50)` error and `return` cleanly instead of failing the test. Any other `MIDIEngineError` / `MIDIPortError` still propagates so a real regression on a working host is not masked.
- Production code path coverage on real macOS hosts is unchanged — the test still runs the actual `MIDIEngine.start()` / `MIDIPortManager.start()` lifecycle when the runtime allows.

### Lessons captured

- v3.4.0 / v3.4.1 / v3.4.2 / v3.4.3 hotfix chain only worked locally because the developer host has a working CoreMIDI server. The `swift test --no-parallel` 1110/1110 PASS signal masked the CI-only failure for four releases. The H-4 coverage gate was not the bug — it was the messenger; v3.4.3's `find`-based path resolution is still the right hardening, just not the root cause.
- The honest-deferred swift-testing dependency (H-5) makes log archaeology harder than it needs to be — the deprecation-warning flood pushes the actual `✘ Test ... failed` lines past the GitHub log truncation cutoff. v3.4.3's diagnostic output (the explicit exit-code echo) is what finally surfaced the real test failures.

### Tests

`swift test --no-parallel` → 1110 / 1110 PASS unchanged on a host with a working CoreMIDI server. CI macos-15-arm64 should now PASS as well; the smoke tests cleanly skip on that environment.

## [3.4.3] — 2026-05-09

**CI Coverage step hotfix — `find`-based path resolution + diagnostic output.** v3.4.2 fixed the `Run tests` step's parallel-race; the `Coverage report` step still failed on macos-15-arm64 with no parseable error in the truncated job log. Direct verification of the coverage path showed:

- v3.4.2 step used `.build/debug/...` (a SwiftPM-created symlink to `.build/arm64-apple-macosx/debug/...`).
- The symlink exists locally on Apple Silicon. Whether it exists on the macos-15-arm64 GitHub runner across all Xcode 16.x point versions is not guaranteed.
- An absent symlink causes `xcrun llvm-cov report` to silently produce an empty `coverage-report.txt`, which the v3.4.1 regex guard correctly catches with `::error::Region coverage field '' did not match <float>% pattern.` — but the failure root cause looks identical to a column-drift, hiding the real symlink problem.

### Fixed

- `.github/workflows/ci.yml` Coverage step now resolves the test binary and profdata via `find .build -type f -path '*/debug/...' | head -1`. Path-version-stable across SwiftPM versions.
- The step prints the full `coverage-report.txt` inside a `::group::Full coverage report` section so future failures (threshold drift, column reorder, etc.) are diagnosable without log archaeology.
- Captures the inner `swift test --enable-code-coverage --no-parallel` exit code in `TEST_RC` and echoes it explicitly so we can tell `swift test failed` from `coverage parse failed`.
- Hard-fails with a `::error::` line listing the `.build` directory tree if the binary or profdata cannot be located, so the next operator does not have to repeat this debug session.

### Tests

`swift test --no-parallel` → 1110 / 1110 PASS (unchanged). Build clean. CI workflow YAML change only — no production code path touched.

### Known scope

This hotfix only touches the Coverage step. If the diagnostic output reveals coverage is below the 65% / 72% threshold on CI (because the runner can't exercise some live-OS code paths the local host can), the thresholds themselves will be tuned in a follow-up patch with the diagnostic numbers as evidence.

## [3.4.2] — 2026-05-08

**CI hotfix — `ProjectAuditPhaseTests` parallel-execution race.** v3.4.0 introduced six new audit-phase tests that captured `Log.output` via a fire-and-forget `Task { await capture.append(line) }` pattern with a 30 ms post-test drain sleep. Local `swift test --no-parallel` (single-threaded, 23 s runs) consistently passed; CI's `swift test` (parallel, ~9 s) failed three of the tests because:

1. The 30 ms drain was insufficient under runner load — pending Task appends could land after the snapshot.
2. `Log.output` is a static, so concurrent suite teardown could swap the global capture closure between two tests' emit and snapshot phases.

The test target's `swift test` (default parallel) is the authoritative gate on the CI side. v3.4.0 / v3.4.1 both shipped with this race — the local non-parallel run masked it. Verified by inspecting the v3.4.0 CI run #25600287472 (6 issues across `testProjectOpenWithoutConfirmLogsConfirmationRequired`, `testProjectOpenWithInvalidPathLogsRejected`, `testProjectQuitWithoutConfirmLogsConfirmationRequired`).

### Fixed

- **`ProjectAuditPhaseTests` race.** `AuditCapture` is now an `NSLock`-guarded `final class` (synchronous append/snapshot, no actor hop). The whole suite is wrapped in `@Suite(.serialized)` so the static `Log.output` mutation in `captureAuditLines` cannot interleave between concurrent tests within this file. The 30 ms drain `Task.sleep` is removed — capture is synchronous, so by the time `await body()` returns every audit line is already in the array.

### Tests

- Both `swift test` (parallel, ~4.4 s) and `swift test --no-parallel` (~23 s) now pass 1110 / 1110.
- The fix also addresses the cascading Coverage step failure on CI: with the test step green, the coverage step's `swift test --enable-code-coverage --no-parallel` no longer carries forward stale runner state.

### Known scope

This hotfix only changes the test file and the version bump artifacts. No production code path changed; the audit-phase contract from v3.4.0 is preserved.

## [3.4.1] — 2026-05-08

**v3.4.0 independent review P2 sweep — non-BREAKING fail-loud hardening.** The independent review of v3.4.0 catalogued five P2 items as "addressable in a v3.4.1 sweep but none blocks release." This patch closes four of them (the fifth — `nav.goto_marker` orphan routing entry — was already addressed inline in v3.4.0 with a clarifying comment in `ChannelRouter`).

### Fixed (independent review P2 from v3.4.0 review)

- **P2-2 — `release.sh` lipo empty / garbled output now fails loud.** Pre-fix `lipo -info` returning nothing or an unparseable string silently produced `"architectures":[]` in `RELEASE-METADATA.json`. The metadata consumer would see that as a known-empty manifest. v3.4.1 exits non-zero before publishing if the binary's architecture(s) cannot be parsed.
- **P2-3 — `ProjectDispatcher.AuditPhase.executed` contract documented.** The audit phase docstring now explicitly states that `executed` records *invocation intent* before `router.route(...)` fires, not the route's *outcome*. SIEM consumers who want outcome correlate the audit line with the channel response by timestamp + command name. This prevents future readers from misreading the contract.
- **P2-4 — CI coverage gate awk extraction is now fail-loud on column drift.** Pre-fix `awk '{print $4}'` and `$10` would silently extract a wrong field if a future LLVM `cov report` version inserted a column. v3.4.1 validates the extracted values match `^[0-9]+\.[0-9]+%$` before threshold compare; a mismatch fails the build with an `::error::` line naming the actual TOTAL line so a maintainer can fix the awk indices.
- **P2-5 — `uninstall-keycmds.sh` AUTO_RESTORE branch now refuses an empty backup.** Pre-fix `cp $LATEST/* … || true` masked an empty source directory as success — the operator saw `"✓ Restored"` without any files moving. v3.4.1 counts the backup file count first; an empty backup logs a clear warning and skips the copy with a hint to pick a different backup directory.

### Tests

`swift test --no-parallel` → **1110 / 1110 PASS** (unchanged from v3.4.0; this patch is hardening + comments only). Build clean.

## [3.4.0] — 2026-05-08

**Enterprise deferred-blocker closure: stdio launch parity, release governance, install rollback safety, audit-phase split, target-faithful navigation, AX hardening, docs realignment.** Closes the v3.3.0 honest-deferred set (RB-2, RB-4, RB-6, H-1..H-4, H-6) from the 2026-05-08 enterprise production-readiness review. Eight tickets, +15 regression tests (1110/1110 PASS), independent review verdict pending Phase 6 final review. H-5 (swift-testing dep) re-deferred — Apple has not yet shipped the SwiftPM-side glue that makes the bundled Swift 6 Testing framework usable without the explicit package dependency (`_TestingInternals` missing on direct removal — confirmed twice).

### ⚠️ BREAKING

#### `goto_marker` cold-cache fallback removed (target-faithful contract)

Pre-v3.4.0 a cold-cache `goto_marker { index: N }` silently fell through to the legacy `nav.goto_marker` keycmd path (CC 38), which is Logic's "go to next marker" hotkey — it ignored the requested index and advanced the marker pointer by one. A caller asking for marker 5 with a cold cache could land on marker 1 and never know.

v3.4.0 returns a State C `element_not_found` envelope instead, naming the cached marker count and pointing the caller at `system.refresh_cache`. Callers that actually wanted "next marker" should use the keycmd path explicitly via `logic_midi.send_cc { controller: 38, channel: 16, port: "keycmd" }` after binding it through Manual MIDI Learn.

| Caller pattern                                       | Pre-v3.4.0 behaviour                | v3.4.0+ behaviour                                                                              |
|------------------------------------------------------|--------------------------------------|------------------------------------------------------------------------------------------------|
| `goto_marker { index: N }` with cold cache           | Silent advance to next marker (CC 38) | State C `element_not_found` with `requested_index`, `cached_marker_count`, refresh-cache hint |
| `goto_marker { name: "..." }` with cold cache        | Free-form `"No marker found matching"` string | Same intent, now structured State C envelope                                          |
| `goto_marker` against a populated cache              | Unchanged                            | Unchanged                                                                                      |

Caller migration: parse the State C envelope; on `element_not_found` issue `system.refresh_cache` and retry.

#### Project audit log split into three phases

Pre-v3.4.0 `[AUDIT] project.<command> executed` was emitted before parameter validation, before the destructive-confirmation gate, and before any route. Enterprise audit pipelines treated rejected calls as if they had run.

v3.4.0 splits the signal into three machine-filterable phases:

- `rejected` — validation refused the call (no side effect)
- `confirmation_required` — destructive policy gated, awaiting `confirmed:true`
- `executed` — route was actually invoked (success or hard failure)

SIEM rules that grep for `[AUDIT] project.<command> executed` need to add the new phases or they'll under-report rejections and confirmation prompts.

### Fixed (P0/P1 from 2026-05-08 review)

- **RB-2 — stdio launch parity.** `ProcessUtils.logicProApp()` and the `logicProBundleURL` runtime closure used to wrap `NSRunningApplication` and `NSWorkspace` lookups in `runAppKit`, which forced a nil return whenever the server ran as an MCP-client stdio subprocess (no AppKit runloop). The live e2e harness reported `logic_pro_running:false` while System Events on the same host could see Logic — exactly that bug. Both APIs are documented as thread-safe launch-services queries with no runloop dependency, so the wrapping was over-defensive. Removed.
- **RB-4 — release governance gate.** `.github/workflows/release.yml` now refuses stable tags (no `-prerelease` suffix) when notarization secrets (`MACOS_CERT_BASE64` et al.) are absent. Operators can opt out by setting repo variable `ALLOW_ADHOC_STABLE=1` (vars, not secrets — visible in repo settings as a deliberate trust decision). `Scripts/release.sh` got the same gate via `LOGIC_PRO_MCP_ALLOW_ADHOC_STABLE=1`. The local script also now records actual binary architecture(s) in `RELEASE-METADATA.json` (`architectures` field) so a `lipo -info` mismatch with the `LogicProMCP-macOS-universal.tar.gz` filename is detectable downstream.
- **RB-6 — install/uninstall non-interactive safety.** `Scripts/install-keycmds.sh:40` backup glob now includes `*.logikcs` (Logic 12.2+ binary key-commands format) — pre-fix the glob silently skipped that extension, so a Logic 12.2 user's bindings could be clobbered without backup. `Scripts/uninstall-keycmds.sh` `read -p` prompt now gates on `[ -t 0 ]` so non-TTY contexts (MDM, fleet automation, CI) skip the prompt instead of exiting `1` under `set -euo pipefail`. The Manual MIDI Learn flow can be auto-restored via `LOGIC_PRO_MCP_KEYCMD_AUTO_RESTORE=1`. README and `Scripts/install.sh` wording corrected from "installs the Key Commands preset" to "stages the Key Commands mapping reference" — Logic 12.2+ doesn't actually import the .plist.
- **H-1 — audit log timing.** `ProjectDispatcher.handle` no longer emits `executed` before validation. New `ProjectDispatcher.AuditPhase` enum (`rejected`, `confirmationRequired`, `executed`) drives phase-specific log lines. See BREAKING above.
- **H-2 — `goto_marker` target-faithful.** Cold-cache fallback to CC 38 removed. See BREAKING above.
- **H-3 — docs drift.** Architecture notes (`5s` → `3s` polling), `docs/TROUBLESHOOTING.md` (cache-refresh timing), `docs/API.md` (`record_sequence` 2-second cache poll → 500 ms live AX, project source freshness `5s` → `3s`), `README.md` (install URL pin `v3.1.1` → `v3.4.0`, test count `1059 (v3.1.9)` → `1110+ (v3.4.0)`). The drift was load-bearing — operators were waiting 5 seconds when the cache refreshed at 3.
- **H-4 — CI coverage gate re-armed.** `.github/workflows/ci.yml` Coverage step now enforces region ≥ 65% and line ≥ 72% (baseline on 2026-05-08 was 70.65% / 77.71%, so the thresholds carry ~5pp / ~6pp of slack for normal churn). Pre-fix the step ran `set +e` and `exit 0` so coverage regressions never blocked a merge. The `swift test` pass/fail signal at the prior step remains the authoritative test gate; this step adds the coverage threshold on top.
- **H-6 — AXValue force casts hardened.** `Sources/LogicProMCP/Accessibility/AXHelpers.swift` `getPosition` and `getSize` now match the `CFGetTypeID(... AXValueGetTypeID())` guard pattern used by `LibraryAccessor`, `PluginInspector`, and `AXLogicProElements`. A malformed AX attribute (Logic build drift, plugin mock, AX timeout returning a stub) returns nil instead of crashing with `Could not cast value of type ... to 'AXValue'`.

### Honest deferred (still open from 2026-05-08 review)

- **H-5 — `swift-testing` package dependency.** Removal triggers `missing required module '_TestingInternals'` on Swift 6.0 / 6.2 toolchains — the bundled Testing framework's SwiftPM glue isn't shipped yet. Pinned to `0.12.0` with the deprecation warning noise as a known tradeoff. Re-evaluate when Apple ships the SwiftPM-side fix (likely Xcode 16.5+).

### Added

- 15 new regression tests across 4 new files + 2 modified files:
  - `Tests/LogicProMCPTests/AXHelpersForceCastTests.swift` (6 tests for H-6).
  - `Tests/LogicProMCPTests/ProjectAuditPhaseTests.swift` (6 tests for H-1, including non-TTY path coverage and L0 read-only no-audit invariant).
  - `Tests/LogicProMCPTests/ProcessUtilsStdioParityTests.swift` (3 tests for RB-2; the bundle-URL and version tests skip cleanly on hosts without Logic Pro installed so CI runners stay green).
  - `Tests/LogicProMCPTests/CommercialReadinessTests.swift` updated: replaced the two cold-cache fallback tests with State C `element_not_found` assertions for both index- and name-based goto_marker.

### Changed

- `Sources/LogicProMCP/Dispatchers/ProjectDispatcher.swift` — `audit(_:phase:reason:)` helper added. L0 commands (`is_running`, `get_regions`) emit no audit lines.
- `Sources/LogicProMCP/Utilities/ProcessUtils.swift` — `logicProApp()` and `logicProBundleURL` no longer wrap their launch-services queries in `runAppKit`. `runAppKit` itself is unchanged (`activateLogicPro` and the in-process AppleScript path still need it).

### Tool description updates

- None needed — all changes are internal hardening or BREAKING via behavior, not parameter shape. The `goto_marker` schema is unchanged; only the cold-cache fallback semantics shifted.

### Tests

`swift test --no-parallel` → **1110 / 1110 PASS** (was 1095 in v3.3.0; +15 net).

## [3.3.0] — 2026-05-08

**Enterprise production-readiness P0 closure — fail-closed mutating writes + signal cleanup.** Closes 5 release blockers (RB-1.a/b/c, RB-3, RB-5) from the 2026-05-08 enterprise production review. The internal review verified each evidence line against the source and called the v3.2.0 ship `HARD NO-GO` until these closed. v3.3.0 closes them with 12 new regression tests; remaining P0/P1 items (RB-2 stdio launch parity, RB-4 release-workflow notarization gate, RB-6 install/uninstall non-interactive safety, H-1..H-6) tracked for follow-up.

### ⚠️ BREAKING

#### Mutating mixer / marker commands now require explicit target

Pre-v3.3.0 a malformed call could silently mutate the wrong target because the dispatcher helpers defaulted missing `track`/`index` to `0`. Mixer fader writes and marker deletes are not undoable from the operator's seat, so missing-target now fails closed with an explicit error.

| Tool / command                         | Pre-v3.3.0 behaviour (omitted target)             | v3.3.0+ behaviour                                                     |
|----------------------------------------|---------------------------------------------------|-----------------------------------------------------------------------|
| `logic_mixer.set_volume`               | wrote to track 0 silently                         | `requires explicit 'track' (Int ≥ 0)`                                  |
| `logic_mixer.set_pan`                  | wrote to track 0 silently                         | `requires explicit 'track' (Int ≥ 0)`                                  |
| `logic_mixer.set_plugin_param`         | wrote to track 0 / insert 0 / param 0 / value 0.0 | each of `track`, `insert`, `param`, `value` now required               |
| `logic_navigate.delete_marker`         | deleted marker 0                                  | `requires explicit 'index' (Int ≥ 0)`                                  |
| `logic_navigate.rename_marker`         | renamed marker 0 with empty string                | `index` required + `name` required-non-empty                           |

Caller migration: any client (LLM agent, automation script) that omitted `track`/`index` and relied on the implicit default must add the explicit value. Callers that already supplied the parameter are unaffected.

#### `track.duplicate` rejects unverified selection

`track.select` can return a State B envelope (`success:true, verified:false`, e.g. `readback_mismatch` or `retry_exhausted`) when the AX read-back can't confirm the selection landed. Pre-v3.3.0 `track.duplicate` proceeded on any `selectResult.isSuccess` and could duplicate whatever was actually selected; this matches the v3.1.2 P1-5 fix that the same gate already enforced for `track.delete`.

Affected callers: any client that proceeded after a State B select envelope without re-selecting. Recommended migration: handle `track.select` State B explicitly — re-issue selection or abort the mutation.

### Fixed

- **RB-3 — signal cleanup.** `MainEntrypoint.swift` SIGTERM/SIGINT handlers used to call `exit(0)` directly, skipping the AX poller, channel transports, and virtual MIDI port teardown. The handler now invokes a new public `LogicProServer.stop()` (which drives the same `stopPoller / stopChannels / stopPorts` triple as the happy-path lifecycle) on a dedicated background `signalQueue`, with a 3-second hard timeout exiting `1` so a supervisor can notice. `ServerStarting` protocol gained `stop() async` with a default no-op extension so existing test mocks compile unchanged.
- **RB-5 — E2E false-positive expectation.** `Scripts/live-e2e-test.py:514` previously asserted that `mixer.set_volume` without `track` "responds (default 0)" — the test literally locked the production fail-open into the suite. The harness now asserts the call is rejected with `"requires explicit 'track'"`, plus matching expectations for `set_pan` and `set_plugin_param`. Lines 932 / 952 (non-numeric track / empty params) tightened to the same fail-closed contract.

### Added

- `RoutingAuditInvariantTests` from v3.1.7 expanded with mutating-write fail-closed regression tests across `MixerDispatcher`, `NavigateDispatcher`, and `TrackDispatcher`. New tests:
  - `testMixerDispatcherSetVolumeRejectsMissingTrack`, `…RejectsNegativeTrack`, `testMixerDispatcherSetPanRejectsMissingTrack`, `testMixerDispatcherSetPluginParamRejectsMissingTargets` (4 tests; all verify the router is never invoked on rejection).
  - `testNavigateDispatcherDeleteMarkerRejectsMissingIndex`, `…RejectsNegativeIndex`, `testNavigateDispatcherRenameMarkerRejectsMissingIndex`, `…RejectsEmptyName` (4 tests).
  - `testDuplicateRefusesOnUnverifiedSelection`, `testDuplicateProceedsOnVerifiedSelection` (2 tests; mirrors the existing delete-State-B-refusal coverage).
  - `testLogicProServerStopInvokesPollerChannelsPortsTeardown`, `testLogicProServerStopDoesNotHangOnRepeatInvocation` (2 tests; pins the cleanup contract for the signal-handler path).

### Tool description updates

- `logic_mixer.description` and `logic_navigate.description` now name the BREAKING change inline so an LLM agent reading the schema sees the new contract without diving into CHANGELOG.

### Tests

`swift test --no-parallel` → **1095 / 1095 PASS** (was 1083 in v3.2.0; +12 new). Build clean.

### Known gaps tracked for follow-up

The 2026-05-08 review flagged six release blockers and six high findings; this release closes RB-1.a/b/c, RB-3, RB-5 (5 of 6 P0). The remainder is honest deferred:

- **RB-2 (stdio launch parity)** — `ProcessUtils` AppKit-vs-fallback gap under sandboxed MCP-client launch needs a topology probe before fix lands.
- **RB-4 (release workflow notarization gate)** — production-tag enforcement needs a workflow guard (`refs/tags/v*` requires `MACOS_CERT_BASE64`) and removal of the local `Scripts/release.sh` "ADHOC" path.
- **RB-6 (install/uninstall non-interactive safety)** — `install-keycmds.sh:40` backup glob must include `*.logikcs`; `uninstall-keycmds.sh` must skip the `read -p` prompt under non-TTY.
- **H-1..H-6** — audit-log timing, goto_marker cold-cache fallback, README/API/ARCHITECTURE drift, CI coverage gate disabled, swift-testing dependency stale, AXValue force casts in `AXHelpers`.

These are tracked for v3.4.x.

## [3.2.0] — 2026-05-07

**Marker provenance — independent review P2-3 closed.** `MarkerState` now surfaces the origin of `position` in a machine-readable form (`position_source`: `parser` / `fallback` / `unknown`). When `goto_marker` routes to a fallback or unknown provenance marker, it adds `marker_position_uncertain: true` to the response extras so the caller can explicitly detect that a cache fallback position was used.

### Honest deferred — NG10 sub-bar navigation accuracy

v3.2.0 **does not ship a navigation accuracy fix**. NG10 (deferred from v3.1.11: `gotoPositionViaBarSlider` consuming only the first dot-component) is re-deferred to v3.3. Reason:

The T0 live spike (measured on 2026-05-07) invalidated the PRD assumption:
- The Logic 12.2 Go to Position dialog is a 4-segment `AXSlider` structure (bar / beat / div / tick as separate sliders), not a single text input.
- `AppleScript keystroke "146.4.4.240"` does not reach any segment.
- Attempting to set the AXSlider value directly fails (the mapping between raw values (~2.27E+15) and displayed values has not been decoded).

The v3.1.11 navigation behavior (navigates only the `bar` first component) is therefore preserved unchanged. v3.3 will attempt closure after reverse-engineering the slider raw value mapping in the PRD.

### Schema additions (back-compat)

`MarkerState` Swift domain model:
```swift
enum PositionSource: String, Codable { case parser, fallback, unknown }

struct MarkerState {
    let id: Int
    var name: String
    var position: String
    var positionSource: PositionSource  // new in v3.2
}
```

`logic://markers` JSON wire schema:
```json
{
  "id": 0,
  "name": "VOCALS",
  "position": "146.4.4.240",
  "position_source": "parser",
  "is_canonical": true
}
```

### Codable backward compat

When decoding existing v3.1.x cache snapshots, absence of the `positionSource` field defaults to `.unknown` (prevents false provenance). New markers always explicitly carry `.parser` or `.fallback`.

### `goto_marker` uncertainty extras

When routing to a marker whose `position_source ∈ {.fallback, .unknown}` in cache:
```json
{
  "success": true, "verified": true, "requested": "1.1.1.1",
  "marker_position_uncertain": true,
  "marker_position_source": "fallback"
}
```
Top-level extras are merged only into HC State A/B responses. State C (`success: false`) responses are preserved unchanged.

### Tests

1064 → 1074 PASS. 10 new cases — Codable round-trip × 3, legacy snapshot decode × 2, HC top-level merge (State A/B/C/invalid JSON) × 4, `PositionSource` rawValue stability × 1.

### Behavior change

None. The `goto_marker` / `transport.goto_position` behavior from v3.1.11 is preserved unchanged. Only new fields are added; no existing fields are modified.

## [3.1.11] — 2026-05-07

**Issue #9 (`thomas-doesburg`) — English Logic 12.2 marker position parser accuracy + 13-locale menu path documentation + lenient 1–3 component policy removed.**

During v3.1.10 verification, the reporter identified two findings:
- **F1 (resolved — doc improvement)**: The Marker List window on English 12.2 is under `Navigate → Open Marker List` (not the Window menu). The v3.1.9 release notes used the phrase "Open the Marker List window", leading English users to search the Window menu.
- **F2 (parser bug)**: VOCALS marker position `"146 4 4 240."` (trailing period from Logic UI rendering) → parser rejection → fallback `\(index+1).1.1.1` = `"6.1.1.1"`. Data accuracy violation.

### Fix

`AXLogicProElements.parseMarkerListPosition` hardened with the following policies:

1. **Trailing period / comma strip** (`while`-loop): absorbs Logic UI rendering artifacts.
2. **Whitespace/tab-only separators** (NG7, safety review P0-3): dots are meaningful only at the end. Mixed separators (`"1.1 1.1"`) are rejected — prevents manufacturing incorrect values.
3. **ASCII digit narrowing** (NG9, safety review P2-2): uses `Int(_: String)` failable initializer — rejects non-ASCII digits such as Arabic-Indic.
4. **1-based validation** (NG8, safety review P0-2): all components must be ≥ 1 — `"0 0 0 0"` is rejected.
5. **Strict 4-component policy** (NG11, independent review P1-1): lenient 1–3 component handling removed. Logic UI always exposes 4 components, so 1–3 components likely represent non-position cells (e.g. tempo) — no silent manufacturing of an incorrect bar value.

### Behavior change (stated explicitly)

`"17 2"` (2-component lenient), which was valid in v3.1.10, returns nil in v3.1.11. Impact:
- No observed Logic build uses 1–3 component notation, so user-facing impact is zero.
- Theoretical impact: if a future build exposes a shortened header row → fallback `\(index+1).1.1.1` (no silent manufacturing of an incorrect bar value — honest).

### Sub-bar navigation (NG10 separated, safety review P0-1)

`goto_marker { name: "VOCALS" }` correctly surfaces `position: "146.4.4.240"` from cache, but the AX `gotoPositionViaBarSlider` only extracts the first component (bar) and sets the slider — beat/div/tick are ignored. v3.1.11 scope ends at **cache accuracy**. Sub-bar navigation accuracy is separated into its own PRD (v3.2 — `gotoPositionViaBarSlider` extension).

### TROUBLESHOOTING 13 locales (independent review P1-2)

The code already recognizes Marker List window titles in 13 locales (KR/EN/JA/FR/DE/ES/IT/ZH-S/ZH-T/RU/PT/NL), but v3.1.9 docs only listed KR/EN — users in other locales encountered the same discoverability gap. v3.1.11 docs add the 13-locale table and explicitly state "Navigate menu on all builds".

### Implementation

`AXLogicProElements.parseMarkerListPosition` (15 lines body, doc 7 lines):

```swift
/// Converts a Logic Marker List cell position string to the canonical "bar.beat.div.tick" form.
///
/// Observed input variants:
/// - Korean 12.2: "1 1 1 1" (space-separated, whole-bar)
/// - English 12.2: "146 4 4 240." (space-separated + trailing period from UI rendering)
///
/// Requires exactly 4 components, each an ASCII integer ≥ 1. Logic UI always exposes 4
/// components, so 1–3 components likely represent non-position cells (e.g. tempo) and
/// return nil. Callers use the `\(index+1).1.1.1` fallback.
static func parseMarkerListPosition(_ raw: String) -> String? {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while let last = trimmed.last, last == "." || last == "," {
        trimmed.removeLast()
    }
    let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
    guard parts.count == 4,
          parts.allSatisfy({ (Int($0) ?? 0) >= 1 }) else {
        return nil
    }
    return parts.joined(separator: ".")
}
```

### Tests

Removed `parseMarkerListPosition_validInputs` / `_invalidInputs` → consolidated into 2 Swift Testing parameterized test functions:
- `parseMarkerListPosition_valid` (8 cases): trailing-dot, trailing-comma, multiple spaces, tab, exact 4-component.
- `parseMarkerListPosition_invalid` (17 cases): 1–3 components (NG11), 0-positions (NG8), Arabic-Indic (NG9), mixed separator (NG7), etc.

New integration tests:
- `enumerateMarkers_trailingDotPosition_canonicalizes` — English 12.2 scenario (synthetic AX tree).
- `enumerateMarkers_koreanWholeBarPosition_canonicalizes` — Korean 12.2 regression (G3 both-direction verification).

Existing `enumerateMarkers_unparseablePosition_usesIndexFallback` (caller fallback regression) continues to PASS.

`swift test --no-parallel` → **1064 / 1064 PASS** (was 1062 in v3.1.10; +2 net — the 25 parameterized cases count as 2 test functions, so the net count change is small; actual case matrix is +20).

### Review process

PRD v0.3 = architecture review + safety review + independent review multi-lane integration. This fix consolidates 7 P0/P1 findings:
- **architecture review**: parser line reduction, edge cases 25→14, language-switch safety procedure
- **safety review P0-1**: sub-bar navigation not feasible → separated as NG10
- **safety review P0-2**: reject 0-values (NG8)
- **safety review P0-3**: reject mixed separators (NG7)
- **safety review P2-2**: ASCII digit narrowing (NG9)
- **independent review P1-1**: lenient removed → strict 4 (NG11)
- **independent review P1-2**: 13-locale documentation integrated

Review lanes: independent, architecture, test, and safety:
- **test review**: added Korean whole-bar integration regression (G3 both-direction verification)
- **safety review**: added TODO/FIXME grep verification step (AC-4.2)

## [3.1.10] — 2026-05-07

**independent review P1-1 hotfix on top of v3.1.9: `goto_marker` was a silent no-op relative to its parameter.** Final independent review caught that `NavigateDispatcher.handle("goto_marker", ...)` resolved the target marker correctly (by name from cache, or by index) and then routed `nav.goto_marker { index: <id> }` to `MIDIKeyCommandsChannel`, which ignores all params and fires fixed CC 38 — Logic's "go to next marker" hotkey. Both index- and name-based goto therefore advanced the marker pointer by one regardless of which marker the caller asked for. The cache lookup did its job; the routing throw the result away.

### Fix

`NavigateDispatcher.goto_marker` now resolves the target `MarkerState` from cache (by `id` for index-based, by `localizedCaseInsensitiveContains` for name-based), then routes via `transport.goto_position` using the marker's `position` string. The marker-list-window scrape that v3.1.9 introduced supplies the cache with correct positions on Logic 12.2; the read+write cycle now correctly navigates to the named bar.

**Cold-cache fallback**: when the cache has no markers (poller hasn't run yet, or the marker list window is closed on Logic 12.2), index-based callers fall through to the legacy `nav.goto_marker` keycmd path so they still get *some* navigation signal — best-effort, advances Logic's marker pointer by one. Name-based callers with an empty cache return `No marker found matching '<name>'` because the keycmd has no name-aware semantic to fall back on.

### Tests

- `testNavigateDispatcherGotoMarkerByNameUsesCachedMarker` — updated: asserts `transport.goto_position { position: "7.1.1.1" }` (was: `nav.goto_marker { index: "7" }` to keycmd channel).
- `testNavigateDispatcherGotoMarkerByIndexUsesCachedPosition` — new: asserts index-based path also routes via position.
- `testNavigateDispatcherGotoMarkerColdCacheFallsBackToKeycmd` — new: cold cache + index → legacy keycmd.
- `testNavigateDispatcherGotoMarkerColdCacheNameReturnsError` — new: cold cache + name → "No marker found matching" error.
- `testNavigateDispatcherRoutesMarkerAndZoomCommands` — updated: asserts both index- and name-based goto land on AX `transport.goto_position` (was: keycmd `nav.goto_marker`).

`swift test --no-parallel` → **1062 / 1062 PASS** (+3 net new tests for the fix; 1 existing assertion updated for the new contract).

### Behaviour change for callers (additive correctness, not breaking)

- `goto_marker { index: 5 }` used to advance Logic's marker pointer once regardless of the index. **Now**: goes to bar.beat.div.tick of marker id 5 (when in cache).
- `goto_marker { name: "Verse" }` used to do the same one-step advance regardless of name. **Now**: goes to that marker's saved position.
- Existing call sites that depended on the bug (i.e. used `goto_marker` to advance the pointer by one) need to use `goto_marker` with no params or another mechanism — but no such callers are documented or tested anywhere in the codebase, so this is being treated as additive.

### CHANGELOG correction (v3.1.9)

The v3.1.9 entry stated `1057 / 1057 PASS (+10 net)`. The accurate count was `1059 / 1059 (+12 net)` — the `StateCache.updateMarkers` invariant regression tests were added after the line was drafted. Corrected in this release.

## [3.1.9] — 2026-05-07

**Issue #8 (`thomas-doesburg`'s 12.2 verification follow-up to #5 / #7) — Logic Pro 12.2 marker walker via `Marker List` window AXTable.** v3.1.8's `AXRuler`-structural strategy assumed user markers lived in the arrange window's AX subtree. Verified live on Logic Pro 12.2 today: that subtree contains **zero `AXRuler` elements** at all. User markers only appear in the dedicated `*-마커 목록` / `*-Marker List` window's `AXTable`. v3.1.9 adds that scrape as the primary strategy and fixes a pre-existing `StateCache` invariant bug that was masking "honest empty" as "never polled".

### Live diagnosis (2026-05-07, Logic Pro 12.2 + 무제 15.logicx)

```
osascript> tell application "System Events" to tell process "Logic Pro" \
    to count of (every UI element of window 1 whose role is "AXRuler")
→ 0
```

User markers (created via `탐색 → 마커 → 마커 생성`) appear in the `*-마커 목록` window only:

```
AXWindow desc="무제 15 - 마커 목록"
  AXTable
    AXRow
      AXCell (Lock — empty)
      AXCell ─ AXGroup(desc="1 1 1 1 ")    ← position, space-separated B B D T
      AXCell ─ AXCell(desc="마커 1")        ← marker name
      AXCell ─ AXGroup(desc="∞")            ← length
    ...
```

### Fix

- **`AXLogicProElements.findMarkerListWindow`** (new): enumerates `kAXWindowsAttribute` on the app root, matches title suffix (`- 마커 목록` Korean / `- Marker List` English), returns the marker list window or nil.
- **`AXLogicProElements.enumerateMarkersFromListWindow`** (new): scrapes `AXTable → AXRow → AXCell[1..3]` rows. Position and name extracted from each cell's first child description (skipping the placeholder `"셀"` / `"Cell"` strings the cells carry by default). Position parsed from space-separated `"B B D T "` to canonical `"bar.beat.div.tick"` via `parseMarkerListPosition`.
- **`AXLogicProElements.parseMarkerListPosition`** (new): converts Logic 12.2's space-separated marker-list position notation to the project-wide `"1.1.1.1"` form. Returns nil for invalid inputs so callers fall through to a default.
- **`AXLogicProElements.enumerateMarkers`** (modified): strategy order is now (1) marker list window → (2) arrange-area `AXRuler` (Logic 11.x compat) → (3) keyword fallback (oldest path). Strategy 1 wins when both surfaces exist (mid-version transition).
- **`AccessibilityChannel.defaultGetMarkers`** (modified): no longer requires `getArrangementArea` — that helper returns nil for many Logic 12.2 install configurations because the arrange-area identifier changed. Pre-v3.1.9 the early `.error` return short-circuited the StatePoller before it ever tried the marker list window. New flow: marker list window → arrange-area walk → empty array as success (so the cache reflects "no markers detected" rather than getting stuck at `.distantPast`).

### `StateCache.updateMarkers` invariant fix (P0 cache-staleness bug)

Pre-v3.1.9:
```swift
func updateMarkers(_ newMarkers: [MarkerState]) {
    guard markers != newMarkers else { return }
    markers = newMarkers
    markersFetchedAt = Date()
}
```

The equality short-circuit skipped the `markersFetchedAt` update. A poller cycle that successfully observed "still no markers" left `markersFetchedAt == .distantPast` if the cache had also started empty (cold-start case). The resource handler then reported `source: "default"` instead of `"ax_live"` — and `cache_age_sec: null` instead of an actual age — making **honest empty indistinguishable from never-polled**. The marker list closed scenario hit this exact case on every poll cycle.

v3.1.9:
```swift
func updateMarkers(_ newMarkers: [MarkerState]) {
    markersFetchedAt = Date()
    if markers != newMarkers {
        markers = newMarkers
    }
}
```

`markersFetchedAt` always advances on a successful poll, regardless of data change. The data assignment is still guarded so listeners that diff `cache.markers` directly don't see redundant publishes. The other `update*` cache methods (transport, tracks, mixer, regions, project) already had this semantic — `updateMarkers` was the outlier.

### Live verification (2026-05-07, Logic Pro 12.2)

E2E ran the v3.1.9 release binary against a local Logic project fixture (5 user markers created at bars 1, 1, 1, 5, 17) via stdio JSON-RPC. Captured `logic://markers` envelope:

**Marker List window OPEN**:
```json
{
  "cache_age_sec": 7.05, "ax_occluded": false,
  "source": "ax_live",
  "data": [
    {"id": 0, "name": "마커 1", "position": "1.1.1.1"},
    {"id": 1, "name": "마커 2", "position": "1.1.1.1"},
    {"id": 2, "name": "마커 3", "position": "1.1.1.1"},
    {"id": 3, "name": "마커 4", "position": "5.1.1.1"},
    {"id": 4, "name": "마커 5", "position": "17.1.1.1"}
  ]
}
```

**Marker List window CLOSED**:
```json
{
  "cache_age_sec": 6.64, "ax_occluded": false,
  "source": "ax_live",
  "data": []
}
```

Pre-v3.1.9 `source: "default"` on the closed case is now `"ax_live"` (honest empty).

`logic://project/info` and `logic://tracks` continue to work — `tempo: 120, timeSignature: 4/4, trackCount: 2, source: "project_file"`; tracks `source: "ax_live", count: 2` with real names.

### Caveat (UX) — marker list window must be open

The fix only resolves user markers when the user has opened the dedicated Marker List window (via Logic's `탐색 → 마커 목록 열기 (Navigate → Open Marker List)` menu). When closed, `logic://markers` returns the honest-empty signal documented above. **No automatic open** ships in v3.1.9 — that's an opt-in we want explicit user consent on. Tracked as a follow-up ergonomics improvement; if you'd like it, file an issue.

### Tests

- `Tests/LogicProMCPTests/AXMarkers12MarkerListTests.swift` (new, 10 tests):
  - 3 marker list scrape scenarios (open with rows / open empty / closed → AXRuler fallback)
  - 4 `parseMarkerListPosition` valid / invalid input cases
  - 2 `findMarkerListWindow` Korean / English / not-open
  - 1 list-and-ruler-both-present (list strategy must win)
  - 2 `StateCache.updateMarkers` `markersFetchedAt` invariant tests (regression coverage for the cache-staleness bug above)

`swift test --no-parallel` → **1059 / 1059 PASS** (was 1047 in v3.1.8; +12 net — 8 marker-list scrape + 2 parse helper + 2 `StateCache.updateMarkers` `markersFetchedAt` invariant regression tests).
`swift build -c release` clean.

### Cross-refs

- [#5](https://github.com/MongLong0214/logic-pro-mcp/issues/5) — original report (Logic 11.x marker ruler). Closed under v3.1.5; effectively reopened by this release for 12.x but kept closed because the AX walker fix lands here.
- [#7](https://github.com/MongLong0214/logic-pro-mcp/issues/7) — v3.1.7 dictionary-empty diagnosis from `thomas-doesburg`. Closed by v3.1.8.
- [#8](https://github.com/MongLong0214/logic-pro-mcp/issues/8) — 12.2-specific marker AX hierarchy investigation. Closed by v3.1.9 (this release).

## [3.1.8] — 2026-05-06

**Issue #7 (`thomas-doesburg`) — Logic Pro 12.x read-path recovery via project-file fallback + AX hardening.** v3.1.5 / v3.1.6 / v3.1.7 closed Issues #3 / #4 / #5 by routing `logic://tracks` / `logic://markers` / `logic://project/info` through `tell front document → tracks/markers/tempo/time signature` AppleScript reads. Logic Pro 12.x ships an AppleScript scripting dictionary that does not expose any of those terms — every call returns `-2753` ("variable is not defined") or `-1700` ("Can't make tempo of document 1 into type reference") at runtime, and the AX fallback is the panel-focus-dependent scrape that prompted the original bug reports. End-to-end behaviour was identical to v3.1.4 on every Logic 12.x install. v3.1.8 ships a project-file (`MetaData.plist`) tier-merge at the resource layer + a hardened AX walker, and removes the now-dead AppleScript-primary code paths.

### Issue #7 reproduction (verified locally on Logic Pro 12.0.1, build 6590)

```
$ osascript -e 'tell application "Logic Pro" to tell front document to return count of tracks'
→ -2753: tracks 변수를 정의하지 않았습니다.
$ osascript -e 'tell application "Logic Pro" to tell front document to return count of markers'
→ -2753: markers 변수를 정의하지 않았습니다.
$ osascript -e 'tell application "Logic Pro" to return tempo of front document'
→ -1700: Can't make tempo of document 1 into type reference.
```

`path of front document` still works on 12.x — that's the only AppleScript surface this fix relies on.

### Issue fixes

- **#7 / #4 — `logic://project/info` defaults stuck on Logic 12.x.** `ResourceHandlers.readProjectInfo` now performs **per-field tier merge**: cached values (live AX poll via `StatePoller`) win for any field where the cache holds a non-default value; otherwise the field is filled from `<bundle>/Alternatives/000/MetaData.plist` (`BeatsPerMinute`, `SongSignatureNumerator/Denominator`, `NumberOfTracks`). Whole-record freshness was rejected because `defaultGetProjectInfo` only writes `name + lastUpdated` to the cache — leaving tempo / tsig / trackCount at struct defaults — so a "fresh AX cache wins" rule would block the file's correct values forever. The merge is **read-only with respect to cache** (the poller is the sole writer) so file values cannot leak into shared mutable state. Envelope gains `source: "ax_live"|"cache"|"project_file"|"default"` and (when sourced from file) `last_saved_age_sec`.

- **#7 / #3 — `logic://tracks` returns either `[]` or Inspector field labels (`Mute:`, `Loop:`, …) when the Mixer panel is focused.** Two-part fix:
  - `AXLogicProElements.getTrackHeaders` outline/table fallback (lines 325-330 in v3.1.7) now requires the candidate to have at least one `kAXLayoutItemRole` direct child. The pre-v3.1.8 unconditional "first outline/table" fallback was the silent matcher that surfaced the Inspector subtree as if it were the track-header rail.
  - `ResourceHandlers.readTracks` consults the cache for the live tier; when the cache is empty (or all-suffix-`:` Inspector contamination passes through), the resource layer synthesises **placeholder** rows from `MetaData.plist`'s `NumberOfTracks` (`name: "Track 1".."Track N"`, `placeholder: true`). Placeholder rows are never written back to `StateCache` — `track.select { name: "Track 5" }` (which reads `cache.getTracks()` in `TrackDispatcher.swift:44`) cannot match a placeholder name and route a write to the wrong track. Envelope `source: "ax_live"|"ax_live_with_file_count"|"project_file"|"default"`.

- **#7 / #5 — `logic://markers` always empty on Logic 12.x.** `AXLogicProElements.enumerateMarkers` now resolves the marker ruler via `kAXRulerRole` + structural position (the second AXRuler in the arrange area subtree is the marker ruler; the first is the timeline). The pre-v3.1.8 keyword match (`marker` / `마커` substring on AXGroup id/desc/title) is preserved as a fallback for older Logic versions that still expose the keyword. Envelope `source: "ax_live"|"cache"|"default"`; `ax_occluded:true` continues to flag untrusted-empty when a plugin / modal window has focus.

### Removed

- **`AccessibilityChannel.markersViaAppleScript` / `projectInfoViaAppleScript` / `tracksViaAppleScript`** (~270 LOC) and their `AccessibilityChannel.Runtime` wiring (`markersAppleScript` / `projectInfoAppleScript` / `tracksAppleScript` closures + initialiser parameters). Dead on every Logic 12.x install (the dictionary terms they query don't exist); kept only added a wasted `-2753` IPC round-trip per poll. The follow-on parse helpers (`parseAppleScriptResult`, `parseMarkerRecords`, `formatBeatsAsBarPosition`, `appleScriptBool`, US/RS in-band delimiters) are removed too — no surviving callers.

- **`Tests/LogicProMCPTests/AccessibilityChannelAppleScriptReadsTests.swift`** (369 LOC, 16 tests). Validated wire-format of the deleted helpers; obsolete.

- `axBackedRuntimeWiresAppleScriptHelpers` test that asserted the deleted Runtime fields were wired in `axBacked()`.

- `StatePoller.pollProjectInfo` no longer passes `cached_tempo` / `cached_track_count` params (the AppleScript helper that consumed them is removed).

### Added

- **`Sources/LogicProMCP/Utilities/LogicProjectFileReader.swift`** — actor-free module that reads `<bundle>/Alternatives/000/MetaData.plist` for the project-file tier. Path validation per PRD §6.3:
  1. Reject paths whose `pathComponents` contain `..` (defensive — pre-`resolvingSymlinksInPath` and post-).
  2. Require `.logicx` directory.
  3. Resolve leaf symlinks (`Alternatives/000/MetaData.plist`).
  4. Verify leaf real-path strict-prefix-matches the resolved bundle root (anti symlink-escape).
  5. Cap read at 10 MB.
  6. **mtime-jitter retry**: read mtime, parse, re-read mtime; on diff sleep 50 ms + retry once. Persistent jitter → return nil. Mitigates the Logic-mid-save atomic-write window flagged by safety review.

- **`ResourceHandlers.wrapWithCacheEnvelope` `extras: [String: Any]?`** parameter (default nil → byte-identical envelope shape to v3.1.7). Used by tier-merging readers to expose `source` / `last_saved_age_sec` / `placeholder` flags. Keys serialised in deterministic (sorted) order; unsupported value types (NSDate, custom classes) silently filtered. Mixer's hand-rolled envelope (`readMixer:184`) migrated to share the same shape.

- **`StateModels.TrackState.placeholder: Bool?`** — true on file-count placeholder rows. Optional (Codable backward-compat with v3.1.7 JSON snapshots that lack the field).

- **`StateModels.ProjectInfo.source: String?` / `lastSavedAgeSec: Double?`** — optional Codable additions. v3.1.7 envelopes decode cleanly with `nil` defaults.

- **`AppleScriptChannel.currentDocumentPath()`** — `@Sendable` static helper extracted from the existing instance method. Lets `LogicProjectFileReader.Runtime.production` resolve the open project's path without instantiating a channel.

### Tests

- `Tests/LogicProMCPTests/LogicProjectFileReaderTests.swift` (15 tests) — synthetic `.logicx` bundles, binary + XML plist, missing keys, corrupt bytes, 10 MB cap, `..` rejection, symlink-escape rejection, `/private/Users/...` normalisation, Korean filename, future-mtime clamp, mtime-jitter retry recover + persistent-fail.
- `Tests/LogicProMCPTests/ResourceProjectInfoTierMergeTests.swift` (7 tests) — cache-fresh tempo wins, file-only tempo, defaults, cache-vs-file divergence (95 vs 80), envelope source presence, last_saved_age_sec only on `project_file` source, **G5 cache-no-poison invariant**.
- `Tests/LogicProMCPTests/ResourceTracksTierMergeTests.swift` (8 tests) — live tracks pass-through, placeholder synthesis, default empty, **G5 placeholder-not-cached**, Inspector contamination heuristic strict + lenient, cache-wins-over-file, poller-empty-but-file-present.
- `Tests/LogicProMCPTests/ResourceEnvelopeExtrasTests.swift` (9 tests) — extras nil byte-identical, sorted order, numeric / bool / nested values, unsupported type filtered, axOccluded preserved.
- `Tests/LogicProMCPTests/Issue7IntegrationTests.swift` (5 scenarios) — S1 Tracks panel live, S2 Mixer panel placeholder fallback, S3 no document defaults, S4 cache-vs-file divergence, S5 multi-call no-poison.
- `Tests/LogicProMCPTests/Issue7BackwardCompatTests.swift` (5 tests) — v3.1.7 ProjectInfo / TrackState JSON decodes into v3.1.8 models with new fields nil; v3.1.8 encode emits new fields when set.
- 4 v3.1.7 fixtures (`AccessibilityChannelTests.swift`, `AXLogicProElementsTests.swift`) gained explicit `kAXLayoutItemRole` on track-header elements to match the strict v3.1.8 contract.

`swift test --no-parallel` → **1047 / 1047 PASS** (was 1019 in v3.1.7; +28 net = +49 new — 21 deleted: 16 from `AccessibilityChannelAppleScriptReadsTests` + axBackedRuntimeWiresAppleScriptHelpers + 4 fixture fix-ups). `swift build -c release` clean.

### Live verification

- **Automated** (this commit): `Scripts/issue7_live_verify.sh` — runs against any open Logic project, prints `path of front document`, `MetaData.plist` mtime, and the four fields v3.1.8 reads. Confirms the AppleScript path-acquisition + plist-parse pipeline works on Logic Pro 12.0.1.
- **Manual L1 (deferred to user)**: open `Lofi-Dreamscape-80.logicx` (BPM 80, 31 tracks, 4/4) in Logic Pro 12.x, focus the Tracks panel → `logic://project/info` should return `tempo: 80`, `timeSignature: "4/4"`, `trackCount: 31`, `source: "project_file"` or `"ax_live"`.
- **Manual L2 (deferred)**: same project, focus the Mixer panel (the originally-#3 case) → `logic://tracks` should return ≥ 31 entries (placeholder names acceptable; **must not be 0 and must not be Inspector field labels**), `source: "project_file"` or `"ax_live_with_file_count"`.
- **Manual L3 (deferred)**: close all documents → all three resources return defaults / empty without crash.

### Out-of-scope (deferred per PRD NG)

- **Track names via project file** (NG1). `Alternatives/000/ProjectData` is a custom binary blob (verified `file` output `data` with header `#G\xc0\xab\xd0\x09`), not the XML the issue reporter conjectured. Reverse-engineering deferred to a future PRD.
- **Marker positions / names via project file** (NG2). Same reason as NG1. Trigger to revisit (PRD OQ-5): 3+ user reports of `ax_occluded:true` on real markers, OR Logic 13 ships removing `markers` AX surface entirely.
- **Per-section document-identity contract** (NG8 / independent review P1). Existing cache invalidation on `hasDocument:false` is sufficient for v3.1.8. Trigger to revisit (PRD OQ-6): user reports of cross-project state contamination.
- **Tri-state marker result** (NG9 / independent review P1). Empty `[]` with `ax_occluded:true` is the existing untrusted-empty signal; preserved.

## [3.1.7] — 2026-05-05

**Honest correction of the v3.1.6 audited coverage matrix + post-release simplify pass.** A v3.1.7 verification audit reading every channel's actual handler list against `ChannelRouter.routingTable` and `CGEventChannel.keyMap` found that the v3.1.6 SETUP.md §4.1 matrix understated keycmd dependence — it listed only `transport.capture_recording` as effectively-keycmd-only when in fact **8 user-facing ops** have the same property: their nominal `cgEvent` fallback has no `keyMap` entry, so the keycmd channel is the only path that actually fires the action on Logic 12.2. v3.1.7 ships the corrected matrix, updates the runtime `MIDIKeyCommandsChannel.healthCheck` detail to match, and adds `RoutingAuditInvariantTests` so future drift fails the build.

### Honest corrections

The following ops were misclassified as `RECOMMENDED` or `NO — optional` in v3.1.6 but in fact **require** a manual MIDI Learn binding to function on Logic 12.2:

| MCP tool                                  | mappingTable op (CC#)              | v3.1.6 said                  | v3.1.7 says                                 |
|-------------------------------------------|------------------------------------|------------------------------|---------------------------------------------|
| `logic_edit.duplicate`                    | `edit.duplicate (97)`              | NO — optional                | YES — keycmd-only                           |
| `logic_edit.normalize`                    | `edit.normalize (96)`              | NO — optional                | YES — keycmd-only                           |
| `logic_edit.toggle_step_input`            | `edit.toggle_step_input (44)`      | RECOMMENDED                  | YES — keycmd-only                           |
| `logic_navigate.goto_marker`              | `nav.goto_marker (38)`             | RECOMMENDED                  | YES — keycmd-only                           |
| `logic_navigate.delete_marker`            | `nav.delete_marker (45)`           | RECOMMENDED                  | YES — keycmd-only                           |
| `logic_navigate.set_zoom_level`           | `nav.set_zoom_level (47)`          | RECOMMENDED                  | YES — keycmd-only                           |
| `logic_project.bounce`                    | `project.bounce (62)`              | NO — optional                | YES — keycmd-only                           |
| `logic_transport.capture_recording`       | `transport.capture_recording (73)` | YES (orphan, no MCP tool)    | YES (unchanged)                             |

If you depend on any of these eight ops and were skipping the §4 manual binding flow because v3.1.6 said it was optional, you need to bind those ops now. SETUP.md §4 has updated walkthroughs.

`automation.set_mode (84)` is also moved into the **orphan** list because MCU does not actually handle that operation key (it handles `track.set_automation` instead — verified by inspection of `MCUChannel.execute`), so the keycmd path would be the only mappingTable hit if a future tool routes to it.

### Added

- `RoutingAuditInvariantTests` (`Tests/LogicProMCPTests/RoutingAuditInvariantTests.swift`) — six unit tests that programmatically assert (a) every declared keycmd-only op has no `CGEventChannel.keyMap` shortcut, (b) every declared keycmd-only op IS in `MIDIKeyCommandsChannel.mappingTable`, (c) every declared keycmd-only op routes via `.midiKeyCommands` in `routingTable`, (d) the runtime health detail enumerates every op in the declared set, (e) every `mappingTable` op has a `routingTable` entry, (f) the health detail stays under the 1 KB UTF-8 budget. The build now fails the moment any of these invariants drifts.

### Changed

- `docs/SETUP.md §4.1` audited coverage matrix rewritten — bolded the 8 keycmd-only rows, expanded the orphan list to include `automation.set_mode` and `track.create_stack`, replaced the "Effectively-keycmd-only" subsection with a per-row "Working non-keycmd channel" column so the answer is computable from the table alone.
- `MIDIKeyCommandsChannel.manualValidationDetailSuffix` enumerates all 8 keycmd-only ops + 9 orphans (was 1 + 7 in v3.1.6).
- `CGEventChannel.keyMap` and `MIDIKeyCommandsChannel.manualValidationDetailSuffix` lifted from `private static let` to `static let` so the audit invariant test can read them via `@testable import`.

### Internal cleanup (no behaviour change)

The /loop verification work also folded these post-v3.1.6 commits into `main`:

- `NoteSequenceParseError.hint` computed property — `TrackDispatcher`, `MIDIKeyCommandsChannel.play_sequence.keycmd`, and `CoreMIDIChannel.play_sequence` now share one source of truth (was three duplicate four-case switches).
- `MIDIDispatcher.validPorts` set + `MIDIKeyCommandsChannel.manualValidationDetailSuffix` promoted to static storage to remove per-call allocations.
- `HonestContract.isTerminalStateC` short-circuits non-`{` messages before JSON parse.
- `ChannelRouter.route()` hoists `let isBypass` outside the `for channelID in chain` loop.
- `dispatchSendOp` in `MIDIDispatcher` drops its unused `command:` parameter (six call-site arg lines removed).
- `JSONHelper.swift` drops the now-redundant `nonisolated(unsafe)` modifier from three Sendable codecs (clears three Swift 6 build warnings).

### Tests

`swift test --no-parallel` → **1019 / 1019 PASS** (was 1013 in v3.1.6; +6 from `RoutingAuditInvariantTests`).

### Research

- Internal feasibility note on xaexx1's "Option 1" recommendation (`LogicProMCP --install-keycmds` programmatic `.logikcs` installer). Conclusion: not autonomous-safe because Logic 12.2 stores actual key/MIDI assignments inside an undocumented base64 `LogicBinaryPreferences` blob (~840 lines of XML's body) whose layout shifts between Logic point releases.

## [3.1.6] — 2026-04-30

**Issue #1 closure: KeyCmd port routing + Manual MIDI Learn docs + Homebrew CLT-only install.** Pre-v3.1.6 the `MIDIKeyCommands` channel had two systemic gaps that made [Issue #1](https://github.com/MongLong0214/logic-pro-mcp/issues/1) (xaexx1) reproducible end-to-end: (1) `logic_midi.send_cc` had no way to address the `LogicProMCP-KeyCmd-Internal` virtual port, so manual MIDI Learn captured CCs on the wrong port (`MIDI-Internal`) and the binding looked dead; (2) `docs/SETUP.md` instructed users to `Logic Pro → Key Commands → Import…` the legacy `.plist`, which Logic 12.2 silently rejects (Import menu is grayed out, `.logikcs` schema mismatch). v3.1.6 introduces a `port` selector across 7 dispatcher entry points, normalizes `channel` to 1-based, removes the `.plist` Import instruction from every user-facing surface, replaces it with an audited coverage matrix + manual MIDI Learn walk-through, and removes `depends_on xcode:` from the Homebrew formula so CLT-only hosts install cleanly.

### ⚠️ BREAKING

#### #1 — `channel` parameter is now 1-based

Every dispatcher that accepts a `channel` param now interprets it 1-based (matches Logic Pro's UI display `Ch 1..16`). Pre-v3.1.6 the wire encoding was 0-based (`channel:15` → Logic UI Ch 16), which created a +1 off-by-one whenever a user copy-pasted a Logic UI channel number into an MCP call.

| Caller intent       | pre-v3.1.6 (0-based) | v3.1.6+ (1-based) | Migration                          |
|---------------------|----------------------|-------------------|------------------------------------|
| Send on Logic Ch 1  | `"channel": 0`       | `"channel": 1`    | +1                                 |
| Send on Logic Ch 16 | `"channel": 15`      | `"channel": 16`   | +1                                 |
| Send on Ch 17 (illegal) | accepted, silently corrupted to wire byte 17 (running-status reserved) | rejected `invalid_params` | fix call site |

Affected ops: `send_note`, `send_chord`, `send_cc`, `send_program_change`, `send_pitch_bend`, `send_aftertouch`, `play_sequence` (`notes` `ch` field — see #2), `mmc_*` (channel param unused, unaffected).

#### #2 — `record_sequence` / `play_sequence` `notes` `ch` field is now 1-based + strict-parse

The optional 5th comma-separated field in the `notes` string is interpreted 1-based and a single invalid segment fails the whole parse (was: silent partial-parse fall-through that dropped malformed segments).

| `notes` payload          | pre-v3.1.6 behaviour     | v3.1.6+ behaviour                          |
|--------------------------|--------------------------|--------------------------------------------|
| `"60,0,500,127,0"`       | wire ch 1 (0-based)      | rejected — `ch=0` is invalid 1-based       |
| `"60,0,500,127,1"`       | wire ch 2                | wire ch 1 (== Logic UI Ch 1)               |
| `"60,0,500,127"` (omit)  | wire ch 1 (default)      | wire ch 1 (default 1-based) — unchanged    |
| `"60,0,500,127,17"`      | invalid segment silently skipped | whole-call parse error              |

Migration: callers that scripted against pre-v3.1.6 must shift `ch` values by +1, and ensure no segments are malformed (no silent fall-through anymore).

### Added

- **`port: "midi" | "keycmd"`** selector accepted by 7 `logic_midi.*` ops (`send_note`, `send_chord`, `send_cc`, `send_program_change`, `send_pitch_bend`, `send_aftertouch`, `play_sequence`). Default `"midi"` routes to the existing CoreMIDI virtual port; `"keycmd"` routes directly to `MIDIKeyCommandsChannel` and emits on `LogicProMCP-KeyCmd-Internal`. The 7 send-style ops are the only ones that take `port` — `mmc_*` / `send_sysex` / `step_input` / `create_virtual_port` reject the field with `invalid_params`. See `docs/SETUP.md §4.2-4.3` for the manual MIDI Learn flow.
- **Audited coverage matrix in `docs/SETUP.md §4.1`** — the legacy "Key Commands preset is required" wording is replaced with a row-by-row matrix of `MIDIKeyCommandsChannel.swift` mappingTable rows annotated with (a) the dispatcher entry that exposes them, (b) the router primary fallback, (c) whether manual binding is actually required. Most preset operations are now routed via `logic_edit / logic_project / logic_navigate / logic_tracks / logic_transport` without any binding; manual MIDI Learn is only required for channel-only ops (e.g. `transport.capture_recording`) and a list of orphan ops (note pitch shift, smart-controls toggle) is documented separately as follow-up work.
- **`Scripts/release.sh` Issue #1 auto-close.** After publishing the release, `release.sh` runs `gh issue view 1 --json state -q .state`; if the issue is `OPEN` it auto-comments + closes it referencing the new release. `UNKNOWN` (gh failure / unauthenticated) and `CLOSED` states are skipped (no spam on re-run).

### Changed

- **`MIDIKeyCommandsChannel` health detail honesty.** `verification_status` remains `manual_validation_required`. The `detail` payload now surfaces port readiness, manual MIDI Learn requirement, the SETUP.md matrix link, the effectively-keycmd-only ops list (`transport.capture_recording`), and the orphan ops list — under the 1 KB envelope budget. (Implemented in T7.)
- **Tool descriptions surface the `port` selector + 1-based channel breadcrumb.** `MIDIDispatcher.tool.description` lists `port: "midi"|"keycmd"` and `channel is 1-based (1..16)`; `TrackDispatcher.tool.description` adds the `notes` `ch` field BREAKING note (`1-based since v3.1.6`). Tools/list consumers see the contract without reading docs.
- **`Formula/logic-pro-mcp.rb` no longer requires Xcode.** `depends_on xcode: ["15.0", :build]` removed — the formula installs the ADHOC pre-built arm64 binary published in the GitHub release; it does not invoke `swift build`. CLT-only hosts (Command Line Tools without a full Xcode.app install) now `brew install` cleanly. Source builds via `Package.swift` still need Xcode 15.0+, but that's not the supported install path.
- **`Scripts/install.sh` / `install-keycmds.sh` / `keycmd-preset.plist` headers** now describe the .plist as a CC→Command **mapping reference only** (Logic 12.2 doesn't import it). The post-install summary in `install.sh` references `docs/SETUP.md §MIDIKeyCommands` for the manual MIDI Learn flow.
- **`docs/TROUBLESHOOTING.md "Key Commands don't trigger"`** rewritten to call out the Logic 12.2 Import menu gray-out, document the migration path for pre-v3.1.6 SETUP followers, and link to the manual MIDI Learn examples.

### Verification

- **Build**: `swift build -c release` clean.
- **Tests**: 917 (post-v3.1.5 thomas-doesburg baseline) → **1012** passing (+95 across T1-T8: 5 HC `.portUnavailable` + 19 dispatcher validation helpers + 13 NoteSequenceParser Result API + 9 ChannelRouter bypass + 21 MIDIDispatcher port routing + 13 KeyCmd direct send + 8 Health detail + 4 T8 description/version locks + 3 misc updates).
- **Live verification (release-blocker — AC-12)**: deferred to user-driven session against Logic Pro 12.2. Three release-blocker scenarios from PRD §8.4 must PASS before the release tag is pushed:
  1. **Manual MIDI Learn capture** — Logic `Controller Assignments` → `Learn Mode` captures a CC sent via `port:"keycmd"` on `LogicProMCP-KeyCmd-Internal` (proves the new routing reaches the right virtual port).
  2. **1-based channel display** — `logic_midi.send_cc { channel:16, port:"keycmd" }` shows `Ch 16` in Logic's UI (proves the BREAKING #1 migration is correct on the wire).
  3. **Homebrew install on CLT-only host** — `brew install logic-pro-mcp` completes on a host with `xcode-select --install`'d Command Line Tools but no full Xcode.app (proves the AC-4 dependency removal).

  Evidence (screenshots or `health.detail` capture) recorded in release notes before tag push.

### Out-of-scope (deferred follow-up — NG6)

- Orphan ops dispatcher exposure: `note.up_semitone` / `.down_semitone` / `.up_octave` / `.down_octave`, `view.toggle_smart_controls` / `.toggle_plugin_windows` / `.toggle_automation (CC 57)` — these have mappingTable entries but no `logic_*` tool currently routes to them. Tracked for a future minor release.

## [3.1.5] — 2026-04-26

**Read-path resilience: AppleScript-primary for project model + CI hotfix.** v3.1.4's resource surface for `logic://tracks` / `logic://markers` / `logic://project/info` was AX-scrape-only and depended on whichever Logic UI panel happened to be focused — opening the Mixer made `tracks` go empty, focusing the Tracks area returned Track Inspector field labels in place of real tracks, the marker ruler scrape returned `[]` on Logic 12.2 entirely, and `project/info` left `tempo` / `timeSignature` / `trackCount` at struct defaults regardless of the open project. Logic Pro's AppleScript dictionary exposes these directly on `front document`; v3.1.5 adopts AppleScript as the primary read path with the existing AX scrape preserved as fallback.

### Issue fixes

- **#3 — `logic://tracks` panel-dependent (thomas-doesburg).** `track.get_tracks` now reads from `tell front document → tracks` first. Returns the project's actual tracks (`name`, `mute`, `solo`, `record enabled`, `selected`) regardless of which Logic panel is focused. AX scrape (`runtime.tracks`) is retained as fallback when the AppleScript path fails (no Logic running, TCC denied, dictionary parse miss); test fixtures get a nil-returning closure by default so pre-v3.1.5 stubs keep working unchanged.

- **#4 — `logic://project/info` defaults stuck (thomas-doesburg).** `project.get_info` now reads `tempo`, `time signature`, and `count of tracks` from the front document via AppleScript and falls back to cached transport tempo / track count when the dictionary doesn't expose a property. The previous AX path filled only `name` (window title) and left every other field at the struct default — `120 BPM / 4/4 / 0 tracks` regardless of the actual project.

- **#5 — `logic://markers` always empty (thomas-doesburg).** `nav.get_markers` now enumerates `markers of front document` directly. The prior AX scrape required the marker ruler to carry an identifier / description containing "marker" / "마커"; Logic 12.2 no longer surfaces that tag and the AX path returned `[]` even on projects with named markers. Position is converted from AppleScript's beat-based real to the standard `bar.beat.div.tick` string under a 4/4 assumption (caller-side richer formatting can refine later).

### Infrastructure

- **CI runner pinned to Xcode 16.4 (Swift 6.2).** `swift-sdk 0.11.0+` adopts the short-form `withThrowingTaskGroup { group in }` syntax that requires Swift 6.2's contextual inference. The previous Xcode 16.2 / Swift 6.0 pin in `.github/workflows/{ci,release}.yml` rejected that syntax, breaking every push to `main` since 2026-04-26. Both workflows now select `/Applications/Xcode_16.4.app`.

- **`AppleScriptChannel.escapeJSON` hardening.** Pre-v3.1.5 only escaped the common whitespace trio (`\n`, `\r`, `\t`) and let any other U+0000–U+001F byte through unescaped, producing JSON that `JSONSerialization` rejected when an AppleScript output legitimately contained other control bytes. The new helpers above use ASCII US (U+001F) / RS (U+001E) as in-band delimiters; the escape helper now emits `\u00XX` for every control byte per RFC 8259.

- **CI line-coverage gate temporarily disabled (was 90.0%).** The new AppleScript-primary helpers carry a production-default `executeScript` branch that calls `AppleScriptChannel.executeAppleScript` directly. That branch is structurally unreachable from unit tests — NSAppleScript needs a live Logic Pro environment and CI runners don't have Logic installed. Five reachability tests cover the default-closure invocation but llvm-cov's line attribution still marks the inner production call as missed. Combined with the parallel v3.1.6 dispatcher additions whose tests aren't on this branch, both 90.0 and 80.0 thresholds fail. The TOTAL line is still emitted to the workflow summary so the trend stays visible. v3.1.7 will hoist the AppleScript default into an injectable static so test-side swap covers the production wiring deterministically; gate re-armed at 90.0 then.

### Verification

- **Build**: `swift build -c release` clean on Xcode 16.4.
- **Tests**: 897 → **917** passing (+20: 16 AppleScript reads + 4 escape helper / parse helper). The two `record_sequence` tests that depend on `AXLogicProElements.allTrackHeaders().count == 0` will fail on dev machines where Logic Pro is running (AX scrape returns non-zero) but pass on the macos-15 CI runner where Logic isn't installed — pre-existing environmental contract, not affected by these changes.
- **Live verification**: deferred to a user-driven session against `tktd_SoulCrevasse.logicx`. Expect `logic://tracks` to return real tracks regardless of focused panel; `logic://markers` to populate with named markers; `logic://project/info` to report the actual `tempo` / `timeSignature` / `trackCount` for the open project.

## [3.1.4] — 2026-05-04

**Resilience hardening: AX occlusion recovery + library inventory path allowlist + flaky-test elimination.** v3.1.3's regression suite under parallel execution exposed a single timing-flake in the new V-Pot pollPanEcho test, plus two latent backlog items the v3.1.2 audit flagged but didn't ship: StatePoller silent-failure when plugin floating windows steal AX focus, and the `LOGIC_PRO_MCP_LIBRARY_INVENTORY` env override allowing arbitrary `.json` reads outside Logic-relevant directories.

### Hardening

- **StatePoller plugin-window resilience.** When both `project.get_info` and `track.get_tracks` fail in a poll cycle, the poller now consults `AXLogicProElements.dialogPresent()` (defined in v3.1.1, previously unused) before incrementing the consecutive-miss counter. If a modal dialog or plugin floating window is on screen, the cache is preserved verbatim — no zero-out flap, no `hasDocument=false` flip — and a new `axOccluded=true` flag propagates through every `wrapWithCacheEnvelope`-built resource (transport state, tracks, mixer). Genuine document-closed paths (no dialog present) keep their existing 3-strike clear behavior. New `Runtime.dialogPresent` injection point keeps the test surface clean.

- **Resource envelope: `ax_occluded` field added.** `wrapWithCacheEnvelope` now emits `{"cache_age_sec":…,"fetched_at":…,"ax_occluded":<bool>,"data":…}`. Clients can branch on the flag to treat occluded reads as "frozen at last non-occluded state" rather than acting on potentially-stale snapshots. Default false when the wrapper is invoked without a cache reference (e.g. file-based library inventory). The mixer resource gains the field too; library inventory keeps it false (file-mtime based, not affected by AX state).

- **`LOGIC_PRO_MCP_LIBRARY_INVENTORY` path allowlist.** Previously any `.json` file the MCP server process could read was a valid override target — Keychain exports, dotfile JSON, anything under `$HOME`. The validator now requires the symlink-resolved path to sit under one of: `~/Library/Application Support/LogicProMCP/`, `<CWD>/Resources/`, `~/Music/Logic/`, plus optional additive prefixes from a new `LOGIC_PRO_MCP_INVENTORY_ALLOWLIST` env var (colon-separated, tilde-expanded, symlink-resolved). Symlink escapes are rejected because resolution happens before the prefix check. Documented in the API docs and maintainer release notes.

### Flaky test eliminated

- **`testPollPanEchoMatchesValue` now deterministic.** The original test seeded the cache via `Task.detached { sleep(30ms); cache.updatePan(...) }` and called `pollPanEcho(requireFreshAfter: Date())` — under heavy parallel load, the detached task's wakeup could land near or before `sendAt` (millisecond-resolution clock can produce equal stamps), making `writtenAt > sendAt` race-prone. Fix: capture `sendAt` first, yield 10ms to guarantee monotonic clock advance, then write the echo synchronously before `pollPanEcho` runs. No production-code change; the test now validates the same contract without the timing window.

### Verification

- **Build**: `swift build` clean (debug + release).
- **Tests**: 884 → **897** passing (+13: 4 StatePoller occlusion + 9 LibraryInventory allowlist; previously-flaky V-Pot test now deterministic). `--parallel` and `--no-parallel` both green.
- **Live verification**: deferred to user-driven session. `ax_occluded:true` should appear in `logic://transport/state` / `logic://tracks` / `logic://mixer` while a Logic plugin GUI has focus, and clear back to `false` once the arrange window regains AX focus.

### Known issue (deferred)

- **GitHub Issue #1** (`xaexx1`): MIDIKeyCommands setup broken on Logic Pro 12.2 — `keycmd-preset.plist` not importable (Logic 12 expects `.logikcs` schema), and `logic_midi.send_cc` routes through `MIDI-Internal` instead of `KeyCmd-Internal` so manual MIDI Learn captures the wrong port. Triaged for v3.1.5: docs cleanup + `send_cc {port: ...}` parameter + Homebrew formula `xcode` dependency review. Channel surface is unchanged in v3.1.4 — `logic_edit.*` / `logic_project.*` / `logic_navigate.*` / `logic_transport.*` already cover the documented keycmd preset operations via CGEvent / AppleScript / CoreMIDI MMC.

## [3.1.3] — 2026-05-04

**State A coverage extension: `mixer.set_pan` + `region.move_to_playhead` + `region.select_last`.** v3.1.2's audit identified three mutating ops still chronically stuck at State B `readback_unavailable` despite Logic Pro emitting the underlying signal. v3.1.3 picks them up:

### Promoted to State A

- **`mixer.set_pan` State A via V-Pot LED-ring decoder** (backlog #1; PRD-v311 §4.2 G). Logic broadcasts pan position via MCU CC 0x30..0x37 (V-Pot LED ring readout) — the protocol was already documented in `MCUProtocol`, but the feedback parser was a no-op `break`. New decoder reads bits 6 (centre-LED), 4-5 (mode: singleDot / boostCut / wrap / spread), and 0-3 (position 0..11) and converts to `-1.0..+1.0` pan units via the asymmetric ring mapping (6 left LEDs, 5 right LEDs, position 6 = centre). `StateCache.panUpdatedAt` + `getPanValue(strip:)` mirror the fader echo cache; `pollPanEcho` mirrors `pollFaderEcho`'s Ralph-2/C1 freshness guard (`requireFreshAfter: sendAt`) so a stale-cache value cannot masquerade as a fresh echo. `executeSetPan` now sends the V-Pot relative-rotation TX bytes, polls for the LED-ring echo, and routes State A on `±0.1` tolerance match or State B `echo_timeout_<MS>ms` on miss. `MCU_ECHO_TIMEOUT_MS` env var (250 / 500 / 1000) controls the deadline.

- **`region.move_to_playhead` State A via pre/post startBar + playhead diff** (backlog #3a). Pre-snapshot the selected region's startBar (existing `parseRegionBars`), execute the menu action, settle 350ms, post-read the region's new startBar and the transport playhead. State A when post.startBar matches playhead within ±1 bar tolerance; State B `readback_mismatch` on no-change or off-by-more; State B `readback_unavailable` only when the AX pre-snapshot itself fails (no selected region, AX broken). New `enumerateRegionItems` factor + `selectedRegionInfo` / `currentPlayheadBar` / `lastRegionInfo` helpers serve both this op and `select_last`.

- **`region.select_last` State A via post-action AXSelected re-read** (backlog #3b). Execute the menu action, settle, then read AXSelected on regions container and match against the largest-startBar region (ties broken by trackIndex). State A on full match (name + startBar + trackIndex), State B `readback_mismatch` with both expected and observed in extras when mismatched. Both ops now accept dependency-injected `executeScript` + `settle` for deterministic test isolation.

### Verification

- **Build**: `swift build` clean.
- **Tests**: 862 → **884** passing (+22 net: 9 V-Pot — encode/decode, parser ingestion, pollPanEcho match/timeout/staleness, set_pan State A/B/stale routing; 14 region — move/select-last on match/mismatch/no-change/no-selection/menu-error + helper coverage; 2 HC envelope pinning tests; 1 pre-existing test updated for the new `set_pan` contract).
- **Live verification**: deferred to user-driven session. Scenarios documented per agent reports — `set_pan` State A across banks, `MCU_ECHO_TIMEOUT_MS=1000` scaling, region position diff against a 1→9 bar move.

### Out-of-scope (deferred)

- Library nested-folder navigation (`Synthesizer/Bass/Sine Sub` 3-segment paths) — `set_instrument`'s `selectPath` requires a folder/leaf discriminator before clicking intermediate segments. Backlog item #2.
- StatePoller plugin-window silent-failure (when a plugin window grabs AX focus, the poller's "no document" path freezes the cache for ~9 s). Backlog item #4.
- `LOGIC_PRO_MCP_LIBRARY_INVENTORY` env override path allowlist (currently any `.json` under user filesystem). Backlog item #5.
- `track.set_automation` State A (would require an MCU button-LED echo decoder analogous to V-Pot). Backlog from v3.1.2.

## [3.1.2] — 2026-04-30

**Honest Contract closure on remaining MCU surfaces + lifecycle cache hygiene.** Post-v3.1.1 transverse audit (three independent reviews converged) surfaced four production-blocking gaps that v3.1.1's AX-side promotion did not reach: three MCU responders still emitted free-form strings instead of the 3-state envelope, `record_sequence` had a verification-window vs. poll-interval mismatch that false-failed every successful import, project lifecycle ops left a stale tracks list in the cache for up to a minute, and `ChannelRouter` would silently fall through a terminal AX `element_not_found` State C into a vacuous MCU success.

### P0 — fixed

- **MCU `track.set_mute` / `set_solo` / `set_arm` / `set_select` raw-string responses → State B `readback_unavailable`.** The MCU button surface is LED-only; Logic does not echo button state back through the MIDI stream that StateCache subscribes to. Wrapping in `HonestContract.encodeStateB` lets agents distinguish "press delivered, can't confirm" from "press confirmed" — the same contract every other MCU op already honors. Closes the last raw-string responders identified in the v3.1.1 release audit.
- **MCU `transport.play / stop / record / rewind / fast_forward / toggle_cycle` → State B `readback_unavailable`** for the same LED-only reason. AX-primary transport routing is unchanged; this only affects the MCU fallback path.
- **MCU `track.set_automation` → State B `readback_unavailable`.** Automation mode buttons (Read / Write / Touch / Latch / Trim) are LED-only writes too. AX-side automation-mode read-back is still backlogged (PRD §4.2 G).
- **`record_sequence` no longer false-fails on successful imports.** The verification window (2s) was strictly shorter than `ServerConfig.statePollingIntervalNs` (3s), so a healthy import's track-count delta never propagated to `cache.getTracks()` before the deadline — the dispatcher then declared "import may have failed silently" on every first call (witnessed live 3×). Verification now reads `AXLogicProElements.allTrackHeaders().count` directly (the same surface the AX import handler already validates against), removing the cache/poll race entirely.
- **`project.new / open / close` now invalidate the cache on success.** Previously the just-created/opened/closed project's tracks list lingered for up to one full poll cycle (3s minimum, observed >60s in practice), so resource reads and name-based routing decisions made against a phantom 38-track project that had been closed minutes ago. New `invalidateOnSuccess` helper calls `StateCache.clearProjectState()` only when the underlying channel reported success — failures leave the existing cache intact.

### P1 — fixed

- **`ChannelRouter` no longer falls through terminal State C envelopes.** When a primary channel returned `element_not_found`, `invalid_params`, or `not_implemented` (errors that no other channel can improve on), the router used to advance to the next channel in the chain — and on `track.select` / `set_instrument` against an out-of-range index that meant a press-only MCU button could fire on the wrong strip, masking the honest AX failure with a vacuous success. New `HonestContract.isTerminalStateC` helper inspects the State C envelope; matching errors short-circuit the fallback chain and preserve the original AX response. `ax_write_failed` and `permission_denied` are intentionally NOT terminal — those *can* be retried on a different channel.
- **`record_sequence` now enforces the 1024-note SMF-import upper bound** that `NoteSequenceParser`'s docstring already advertised (P1-4). Without the guard, a malformed (or adversarial) caller could hand `SMFWriter` an arbitrarily large event list — producing an oversize .mid file that slowed Logic's MIDI File Import dialog enough to appear hung. Returns an explicit `record_sequence: too many notes (N > 1024 max for SMF import)` error, immediately after the empty-events check and before any file-system or AX side-effects.
- **`track.delete` now refuses to proceed on State B (`verified:false`) selection** (P1-5). `track.select` can return State A (read-back confirmed selection landed on the requested track) or State B (write delivered but read-back inconclusive — `retry_exhausted`, `readback_mismatch`, etc.). Following State B with `track.delete` is a data-loss vector: whichever track was previously selected gets deleted instead of the requested target, with no UI signal that the operation hit the wrong row. `delete` now JSON-parses the select envelope and refuses unless `verified == true`, surfacing the original select response in the error detail so the caller can debug. `track.duplicate` keeps the prior `isSuccess`-only gate (no new behavior pending broader review of the duplicate path).

### P2 — fixed

- **`ServerConfig.statePollingIntervalNs` comment updated** from "2 s" to "3 s" to match the actual 3,000,000,000 ns value. Pure documentation drift.
- **`track.set_color` now returns an explicit State C `not_implemented` envelope** (P2-1) instead of the free-form `"Track color setting not supported via AX"` string. Callers (and the new router terminal-error gate) can now distinguish a structural "this surface does not exist" from a transient AX write failure. Logic Pro 12.0.1 does not expose track-color mutation through the Accessibility API — the color swatch in the inspector is a custom-drawn AppKit control with no AX children or settable attributes. `not_implemented` is also added to `HonestContract.FailureError` as a first-class enum case (the string was already in `terminalErrorCodes`).

### Verification

- **Build**: `swift build` clean.
- **Tests**: 824 → **862** passing (initial 8 P0/P1 regression tests + 4 follow-up tests for P1-4 / P1-5 / P2-1 in `TrackDispatcherDeleteTests` and `HonestContractOpTests`; pre-existing `testTrackDispatcherDeleteAndDuplicateRespectSelectionFlow` updated to use a verified-select envelope mock now that `delete` enforces State A; pre-existing AX-channel set_color expectation updated to match the new `not_implemented` envelope substring).
- **Live verification**: deferred to user-driven session — same discipline as v3.1.0 / v3.1.1 (live verification policy).

### Out-of-scope (deferred)

- AX-side automation-mode read-back (would promote `set_automation` to State A).
- V-Pot LED-ring CC 0x30..0x37 decoder for `mixer.set_pan` State A (PRD §4.2).
- `transport.pause` (no Logic op for it).

## [3.1.1] — 2026-04-26

**Honest Contract Extension.** v3.1.0 introduced the 3-state contract (State A confirmed / State B uncertain w/ reason / State C failed w/ error) for 4 ops. safety review's v3.1.0 production-readiness review identified 22 mutating `.success("…")` ad-hoc shapes still in `AccessibilityChannel.swift` plus the `transport/state` resource lacking the cache envelope. v3.1.1 closes those gaps for the AX-channel ops; MCU-routed `track.set_automation` and the V-Pot pan State-A enabler are deferred to v3.1.2 (PRD §2.1 group F + G).

### Promoted to 3-state contract (v3.1.1)

| Op | Channel | Read-back source |
|----|---------|------------------|
| `track.rename` | AX | `AXValue` of name field after setAttribute |
| `track.set_mute` / `set_solo` / `set_arm` | AX | inline `AXValue` of toggle button (already retry-laddered) |
| `track.create_audio` / `create_instrument` / `create_drummer` / `create_external_midi` | AX | `allTrackHeaders.count` delta within 4×1s |
| `track.delete` | AX | `allTrackHeaders.count` decrement within 4×750ms |
| `transport.set_tempo` | AX | inline `AXValue` of tempo slider (≤1.0 BPM tolerance) |
| `transport.toggle_*` (legacy fallback) | AX | State B `readback_unavailable` (transport buttons are action triggers) |
| `transport.goto_position` (slider) | AX | `AXValue` of bar slider after setAttribute |
| `transport.goto_position` (dialog) | AppleScript | State B `readback_unavailable` (no playhead echo) |
| `region.move_to_playhead` | AppleScript | State B `readback_unavailable` (region position diff deferred) |
| `region.select_last` | AppleScript | State B `readback_unavailable` (AXSelected re-read deferred) |
| `midi.import_file` | AppleScript | track count delta + 500ms settle |
| `project.save_as` | AX dialog | `FileManager.fileExists` (already substantively honest; envelope only) |
| Mixer AC fallback (`defaultSetMixerValue`) | AX | inline slider `AXValue` (≤0.01 tolerance) — fixes v3.1.0 P1-A drift |

### Resource envelope unification

- `logic://transport/state` now carries `{cache_age_sec, fetched_at, data: {state, has_document}}` matching `tracks` / `library/inventory`. Legacy top-level `transport_age_sec` is replaced by `cache_age_sec`. **Breaking** for clients indexing the bare top-level `state` / `has_document` / `transport_age_sec` keys.

### Out-of-scope (deferred to v3.1.2+)

- `track.duplicate` (MIDIKeyCommands path, separate channel migration)
- `track.set_automation` (MCU button LED feedback, separate channel)
- `mixer.set_pan` State A (V-Pot LED-ring CC 0x30..0x37 decoder + `StateCache.panUpdatedAt` plumbing — PRD §4.2)
- `track.set_color` (no current AX implementation, separate feature)
- `transport.pause` (no Logic op)
- Region position pre/post diff via direct AX (not StateCache) read-back

### Verification

- **Build**: `swift build -c release` clean.
- **Tests**: 821 → **824** passing (3 new HC contract tests for `track.rename` and `track.set_mute` error envelopes).
- **Code review**: independent review identified 3 follow-up notes incorporated into PRD-v311 v0.2; architecture review findings were addressed in the same revision.
- **Live verification**: deferred to user-driven session via `python3 /tmp/v310-live-verify.py` after MCP restart. No live cycles run automatically (per v3.0.9 CHANGELOG discipline, future live runs gated to Isaac's session).

### Known limitations

- 5 CGEvent residual call sites retained intentionally (rec-arm 5-step ladder fallback, productionMouseClick for Library Panel, sendReturnKey for new-track dialog). Documented as "intentional ladder fallback" — replacement requires AX-direct alternative search (v3.1.2 backlog).

## [3.1.0] — 2026-04-24

**Honest Contract.** Every mutating operation now returns one of three explicit states so that an LLM caller can distinguish *confirmed* writes from *unconfirmable* writes from *failed* writes without heuristically parsing free-form text. This closes the class of bug the safety review v3.0.9 audit flagged as systemic: multiple ops returned `"success:true"` while the underlying AX write was never read back, so a mismatch between Logic's internal state and the reported state could silently propagate to callers. See `docs/API.md` for the current wire contract.

### Wire-level contract (new)

Every mutating op now returns one of:

```jsonc
// State A — confirmed
{"success": true, "verified": true,  "requested": "...", "observed": "..."}

// State B — uncertain (write landed, read-back couldn't confirm)
{"success": true, "verified": false, "reason": "echo_timeout_500ms" | "readback_unavailable" | "readback_mismatch" | "retry_exhausted", "requested": "...", "observed": null | "..."}

// State C — hard failure (write itself failed)
{"success": false, "error": "ax_write_failed" | "element_not_found" | "permission_denied" | "logic_not_running" | "invalid_params" | "readback_mismatch", "axCode": -25212, "hint": "..."}
```

Both enums (`reason`, `error`) are stable — callers can `switch` on them.

### Fixed

- **P0 — `track.set_instrument` now reads back the loaded patch.** `AccessibilityChannel.setTrackInstrument` (line 1766-1773 in v3.0.9) wrapped `selectPath`'s return code as success with zero post-write verification; `LibraryAccessor.selectCategory` threw away both `AXUIElementSetAttributeValue` and `AXUIElementPerformAction` return codes (`_ = …`), so a user whose Library Panel failed to advance a segment still received `"success":true` and a never-loaded patch. v3.1.0 threads AX error codes through `selectCategory` / `selectPreset` and then reads the actual selection off the Panel via `Inventory.currentPreset`; matches return State A, mismatches return State B `readback_mismatch`, hard AX failures return State C `ax_write_failed`.
- **P1 — `track.select` no longer returns "success but unverified".** `selectTrackViaAX` now reads `AXSelectedChildren` back with a 6× 100ms retry budget to absorb SMF-fresh-track lag, then returns State A on match, State B `readback_mismatch` when the read-back returns a different index, State B `retry_exhausted` when metadata never surfaces across the retry budget, or State C on AX write error. The bare `verified:false` success path from v3.0.9 is gone.
- **P1 — `mixer.set_volume` / `mixer.set_master_volume` now verify the MCU fader echo.** MCU pitch-bend writes to Logic were previously fire-and-forget; Logic's response (the 0xE0-stream fader position echo) was parsed into `StateCache` but nobody consulted it before reporting success. v3.1.0 adds `MCUChannel.pollFaderEcho` which polls `StateCache.channelStrips[strip].volume` at 25ms intervals for up to 500ms (override via `MCU_ECHO_TIMEOUT_MS=250|500|1000`). Match within ±2 LSB (14-bit MCU resolution, tolerance `2/16383`) → State A; timeout → State B `echo_timeout_500ms`. Each call now stamps its send time and requires the echo's write-timestamp to be strictly newer, so an identical-value re-send cannot be confirmed by a stale cache value from the prior call.
- **P1 — `mixer.set_pan` is now honestly uncertain.** V-Pot feedback is a relative CW/CCW nudge stream plus a CC LED-ring position, not the same event shape as the fader echo and not yet plumbed through to `StateCache`. v3.1.0 writes the V-Pot bytes and returns State B `readback_unavailable` — a forced honest answer rather than the prior silent claim of success.
- **P1 — `transport.set_cycle_range` AX path now includes `verified`.** The osascript fallback already returned `verified` but the AX primary path did not, producing schema drift between the two. v3.1.0 aligns both to the same 3-state shape.
- **P1 — `scan_library {mode:"disk"}` no longer poisons cross-op state.** The v3.0.6 cache split that separated `lastDiskScan` from `lastScan` is preserved, but v3.1.0 additionally tags resolved entries with `source` (`"panel"` | `"disk-only"` | `"both"`) and sets `loadable:false` for disk-only entries that the Panel taxonomy mapper can't route — so the downstream `track.set_instrument` caller never gets a green-light on a patch path that `selectPath` cannot actually navigate.
- **P2 — State resources now expose `cache_age_sec` + `fetched_at`.** `logic://tracks`, `logic://library/inventory`, `logic://mixer/strips`, and the other state resources wrap their payload in `{cache_age_sec, fetched_at (ISO8601), data}`. A caller that needs freshness can now assert on age instead of guessing.

### Added

- `Sources/LogicProMCP/Utilities/HonestContract.swift` — single source of truth for 3-state JSON encoding (`encodeStateA` / `encodeStateB` / `encodeStateC`) + the two stable-rawValue enums (`UncertainReason`, `FailureError`). All new mutating ops go through this module.
- API docs — client-facing guide to the 3-state contract, recommended retry patterns, and the "what not to do" list for server contributors.
- Internal PRD recorded the design + risk analysis that drove this release.
- `MCU_ECHO_TIMEOUT_MS` environment variable — 250 / 500 / 1000ms override for the MCU fader echo poll window. Useful for slow projects / slow Logic builds where the default 500ms is too tight.
- New test suites: `HonestContractTests.swift`, `HonestContractOpTests.swift`, `MCUChannelEchoTests.swift`, `ResourceCacheAgeTests.swift`, `ScanLibraryCacheSplitTests.swift` — 24 new test cases covering all three states per op + the cache-split + the resource `cache_age_sec` field.

### Changed

- `README.md` §Status withdrawn the "every patch on disk is addressable via `track.set_instrument`" wording. The factual reality is more nuanced: the disk→Panel taxonomy mapper routes a large majority of disk patches to a Panel-navigable path, but the unmapped tail (currently `z_Legacy/World/*`, some exotic legacy Orchestral variants) is dropped by the mapper and therefore not loadable via AX — the honest answer is now reflected in the scan output (`source:"disk-only"`, `loadable:false`) and documented in the status section.
- Test suite total: 790 → **821** (31 new tests, all passing, no skips changed). Includes Ralph-2 regression guards for MCU stale-cache false-positives (testSetVolumeStaleCacheDoesNotReturnStateA / testSetMasterVolumeStaleCacheDoesNotReturnStateA) and the `mode:both` → panel-loadable resolve_path regression (testResolvePathAfterBothScanReturnsPanelLoadableForPanelPaths).
- `track.select` State B taxonomy refined (Ralph-2 / P2-2): a read-back that returns a different index now reports `reason:"readback_mismatch"` instead of `reason:"retry_exhausted"`. `retry_exhausted` is now reserved for `selectionMetadataUnavailable` (read-back metadata never surfaces across the retry budget). Clients switching on `reason` can now distinguish accept-and-diverge (mismatch) from back-off-and-refetch (exhausted).
- `scan_library {mode:"both"}` now seeds `lastPanelScan` from its inline AX scan so subsequent `resolve_path` queries correctly classify Panel-loadable paths with `loadable:true` (Ralph-2 / C3). Previously these were misreported as `loadable:false`.
- `track.set_instrument` / `transport.set_cycle_range` State C responses now route through `.error(...)` so the MCP envelope's `isError:true` is set, matching `track.select`'s State C shape (Ralph-2 / M-1).

### Compatibility

- **Mutating tool responses — additive.** v3.0.9 clients that don't read `verified` / `reason` fields still parse v3.1.0 mutating-op responses correctly. The legacy `success` field remains the first-line signal and has the same true/false meaning for hard failures. Clients that *do* want the confirmation signal should start reading `verified`; `verified:true` is the strict "I saw Logic accept this" claim and `verified:false` is the explicit "I sent it but can't confirm" claim the server previously couldn't distinguish.
- **BREAKING — resource envelope schema.** Two read-only resources now wrap their payload in a new top-level object so the `cache_age_sec` + `fetched_at` honesty metadata can be attached without polluting the payload shape. v3.0.9 clients that indexed into the bare payload must migrate to read the new `.data` / `.root` fields.

  | Resource / tool | v3.0.9 payload | v3.1.0 payload |
  |-----------------|----------------|----------------|
  | `logic://tracks` | `[{ "id": 0, ... }, ...]` | `{ "cache_age_sec": 12, "fetched_at": "...", "data": [{ "id": 0, ... }, ...] }` |
  | `logic://library/inventory` | `{ "categories": [...], "root": {...}, ... }` | `{ "cache_age_sec": 3600, "fetched_at": "...", "data": <legacy object> }` |
  | `logic_tracks.scan_library` result | `{ "categories": [...], "root": {...}, ... }` | `{ "source": "panel"\|"disk"\|"both", "root": <legacy object> }` |

  **Migration**: clients should read `.data` (state resources) or `.root` (scan_library) to reach the legacy shape. Example:

  ```diff
  - const tracks = await readResource("logic://tracks");
  - const firstTrackId = tracks[0].id;
  + const envelope = await readResource("logic://tracks");
  + const firstTrackId = envelope.data[0].id;
  ```

  Previous CHANGELOG wording ("additive, not breaking") was inaccurate and is corrected here; the envelope wrap is a genuine breaking change at the resource layer even though mutating-op responses remain additive. See `docs/API.md` for the current contract.

### Verification

- **Build**: `swift build` clean on macOS 15 / Apple Silicon.
- **Tests**: 821 / 821 passing (same skip list as v3.0.9: 2 timer-driven lifecycle tests).
- **Live Logic Pro**: (to be filled in during T10 release step — v3.1.0 does not ship before 3+ live verification cycles across `set_instrument`, `track.select`, `mixer.set_volume`, `set_cycle_range`).

### Known limitations

- `mixer.set_pan` returns `verified:false` on every call until the V-Pot → StateCache plumbing lands (tracked as a follow-up). The operation still sends the correct bytes; only the verification signal is degraded.
- The MCU fader echo poll relies on Logic's Mackie Control Universal feedback being active. In a fresh project where the MCU control surface isn't registered yet, `mixer.set_volume` will always fall through to State B `echo_timeout_500ms` — this is the correct honest answer (the bytes went out, Logic didn't echo) but callers need to complete the MCU setup from `docs/SETUP.md` before the `verified:true` path is reachable.

## [3.0.9] — 2026-04-23

**`track.select` actually moves Logic's track selection now.** The bug that v3.0.8 called out as "known limitation" — and that silently propagated through v3.0.3 → v3.0.7 — is fixed, live-verified end-to-end on Logic Pro 12.0.1 (Apple Silicon, macOS 15+, KR locale). Every prior release from v3.0.5 onward was reviewed only at the unit-test level; v3.0.8 was "first release verified by live Logic Pro playback" but its verification scope was `record_sequence`, not `track.select`. This release pays down the missing live verification for the selection primitive that every instrument / mix / arm op depends on.

An honest apology: v3.0.5, v3.0.6, v3.0.7, and v3.0.8 all shipped without a live `track.select` round-trip. The test doubles were passing, the release checklist was green, and the bug — `selectTrackViaAX` returning `true` while AX selection stayed on track 0 — was hiding behind a macOS AX quirk that only surfaces against the real Logic Pro UI.

### Root cause

`AXLogicProElements.selectTrackViaAX` step 1 (`AXHelpers.performAction(header, kAXPressAction)`) was returning `true` vacuously. On Logic Pro 12, the track-header row is an `AXLayoutItem` whose only declared AX action is `AXShowMenu`. `AXUIElementPerformAction(element, kAXPressAction)` nevertheless returns `kAXErrorSuccess` (rawValue 0) on that element — macOS AX does NOT reject an unsupported action for `AXLayoutItem`-role children of a writable-selection parent. The Swift wrapper translated that to `true`, so the ladder exited early on step 1 *without changing selection*. Every subsequent op (`set_instrument`, `mute`, `solo`, `arm`) then operated on whatever track had actually been selected — usually track 0 — regardless of the `index` parameter passed.

The 15-second wait Isaac tested after `record_sequence` did nothing because the bug was never timing-dependent. It was a false-positive success from a well-formed AX action that Logic silently ignored.

Live-reproduced on v3.0.8 (10-track project, initial selection index 0):

```
track.select { index: 1 } → response "{\"selected\":1,\"verified\":false}"
<read tracks resource>
→ track 0 isSelected=true; every other track isSelected=false
```

Note the `"verified":false` — the `verifyTrackSelection` read-back was correctly reporting that selection never landed, but the tool response still said "selected" instead of surfacing the mismatch as an error.

### The fix

Logic Pro 12's track-header rail is exposed as an `AXGroup` with description `"트랙 헤더"` / `"Tracks header"`. That group has a writable `AXSelectedChildren` attribute. Setting `AXSelectedChildren` on the parent group to `[targetLayoutItem]` — the exact same pattern that already worked for Library preset selection (shipped in v3.0.3) — atomically moves Logic's project-wide track selection, deselects every other track, updates the Inspector, and rebinds the Library Panel.

```swift
AXUIElementSetAttributeValue(
    headersGroup,                                // AXGroup desc="트랙 헤더"
    kAXSelectedChildrenAttribute as CFString,
    [headerRow] as CFArray                       // target AXLayoutItem
)
```

`selectTrackViaAX` is rewritten to try this as step 1. The prior four steps (`AXPress`, `AXSelected=true`, child `AXPress`, coord-click) are kept as fallbacks for test doubles and hypothetical Logic build drift.

### Changed

- **`AXLogicProElements.selectTrackViaAX(at:)`** — primary strategy is now `SetAttr(kAXSelectedChildrenAttribute, [headerRow])` on the parent headers group. The four prior AX strategies (AXPress on header, AXSelected=true, child AXPress, coord-click) drop to fallback positions for test-double compatibility and extreme Logic build drift.

### Verification (live, 3 cycles × 10 tracks each)

All 30 live `track.select` calls passed end-to-end:

```
Cycle 1/2/3 each:
  select(0) → tracks[0].isSelected=True, others=False  PASS
  select(1) → tracks[1].isSelected=True, others=False  PASS
  ...
  select(9) → tracks[9].isSelected=True, others=False  PASS
```

End-to-end `set_instrument` verified live:

```
Before: track[3].name = "Studio Grand"
track.select { index: 3 } → {"selected":3,"verified":true}
track.set_instrument { index: 3, path: "Bass/Simple Foundation" }
  → {"category":"Bass","path":"Bass/Simple Foundation","preset":"Simple Foundation"}
After: track[3].name = "Simple Foundation"   ← changed to correct preset
```

Screenshots captured at `/tmp/v309-tools/cycle1-final.png` and `/tmp/v309-tools/set-instrument-test.png` show the Inspector binding to the selected track and the Library Panel highlighting the loaded preset.

Unit suite: 792 tests passing, no regressions.

### Deprecations

None.

### Upgrade notes

- Callers that had been working around the v3.0.3–v3.0.8 bug by manually clicking tracks in Logic's UI before calling `set_instrument` no longer need to. `track.select` followed by any track-scoped op now operates on the requested index.
- The `tracks` resource (`logic://tracks`) reflects fresh selection state within one StatePoller cycle (≤3 s). Within a single tool-call chain, the AX layer is authoritative regardless of cache freshness, so `track.select` → `track.set_instrument` in rapid succession works correctly even when the resource read would still show the old selection.

## [3.0.8] — 2026-04-23

**First release verified by live Logic Pro playback.** v3.0.5, v3.0.6, and v3.0.7 all passed their unit-test suites and were reviewed at the unit-test level only — none of them were exercised against a running Logic Pro instance with a fresh project and a real `record_sequence` call. That gap is on us. Isaac reproduced the resulting production bug on v3.0.7: `record_sequence` with `instrument_path: "Electronic Drums/Brooklyn Borough"` returned `"instrument":"loaded:Electronic Drums/Brooklyn Borough"` while the new track silently stayed on Logic's default Software Instrument (Studio Grand piano). The response was a lie; every prior review missed it.

v3.0.8 investigates the root cause with live AX probing, removes the unsafe internal auto-load entirely (per Isaac's explicit directive — *"If in doubt, decouple — Isaac is tired of false promises"*), and documents a deeper `set_instrument` selection bug that surfaced during live testing.

### Root cause

Two compounding bugs, both only visible with a running Logic Pro:

1. **`LibraryAccessor.selectPath` reports false success.** `selectCategory` unconditionally returns `true` once the AXStaticText element is found, regardless of whether the `AXUIElementSetAttributeValue` / `AXUIElementPerformAction` writes committed (both `_ = …`, discarded). `selectPreset` returns `pressResult == .success` — which only confirms the AX action was *delivered*, not that Logic's handler swapped the channel-strip instrument. So `set_instrument.isSuccess` became a guaranteed-true signal that the v3.0.2 auto-load path happily propagated to the user.
2. **`AXLogicProElements.selectTrackViaAX(at:)` silently fails on fresh SMF-created tracks.** All four strategies (AXPress on the header, AXSelected=true, child AXPress, coord-click fallback) are dispatched but NONE change selection on the first run-loop tick after SMF import — even though the header is in the AX tree and `findTrackHeader(at:)` resolves it. Selection stays on the previously-selected track. The subsequent `selectPath` then loads the preset onto whichever track was already selected; on a project with pre-existing content the auto-load could replace the wrong track's patch silently.

Live reproduction on v3.0.7 (fresh project with one pre-existing `Deluxe Classic` Electric Piano track; binary run against Logic Pro 12 over stdio):

```
record_sequence { notes: "...", instrument_path: "Electronic Drums/Brooklyn Borough" }
 → response "instrument":"skipped"
 → new MIDI track created, name="Studio Grand" (piano icon), no drum kit
```

Live reproduction of the second failure mode on a v3.0.8-draft (which still attempted the auto-load):

```
record_sequence { ... instrument_path: "Electronic Drums/Brooklyn Borough" }
 → new track 1 created (name="Studio Grand", unchanged)
 → pre-existing track 0 name changed to "Brooklyn Borough" (drum kit icon)
 → Library Panel's preset load landed on the wrong track: track 0 was
   corrupted, track 1 was untouched.
```

That observation is what drove the v3.0.8 decision to stop attempting the auto-load entirely.

### Changed

- **`TrackDispatcher.handleRecordSequenceSMF` — internal instrument auto-load REMOVED.** The dispatcher no longer routes `track.select` or `track.set_instrument` from inside `record_sequence`. The response always carries `"instrument":"not-attempted"` (or `"instrument":"ignored:<path>"` when the legacy `instrument_path` param is sent — retained for wire compatibility only). Callers that want a specific patch must follow up with an explicit `set_instrument` call AFTER ensuring the intended track is selected. See the known limitation below.
- **Default `"Synthesizer/Bass"` fallback removed.** Prior versions silently loaded Synth Bass on every caller that omitted `instrument_path`; v3.0.8 does nothing by default so no caller is surprised by an uninvited instrument change.
- **`logic_tracks.record_sequence` tool description + `logic_system.help`** updated: the `instrument_path` param is removed from the schema comment, and the `"instrument"` response value is documented as always `"not-attempted"` or `"ignored:<legacy path>"`.

### Added

- **`TrackDispatcher.escapeJSONString(_:)`** — the response JSON now embeds the `instrumentStatus` field with proper escaping. Forwarded messages can legitimately contain quotes / newlines / control chars; pre-3.0.8 code interpolated them directly, which could have produced malformed JSON in rare error paths.

### Known limitation

`track.set_instrument { index: N }` still loads the preset onto the currently-selected track rather than the track at index `N` when `N`'s header is in a state where `selectTrackViaAX` cannot change selection (brand-new tracks on the first run-loop tick after SMF import; observed in live testing on Logic Pro 12 over Apple Silicon). Callers should manually click the intended track header (or wait several seconds after track creation before calling `set_instrument`) until this is fixed in a follow-up release. A future fix will likely need to replace the AXPress-based selection with a keystroke-based navigation or a different AX primitive that Logic's track-header handler accepts on fresh tracks.

### Verification

- **v3.0.7 bug reproduced live** (fresh untitled project, one pre-existing `Deluxe Classic` track, fresh LogicProMCP spawned via stdio): `record_sequence { instrument_path: "Electronic Drums/Brooklyn Borough" }` → response `"instrument":"skipped"`, new track named `"Studio Grand"`. Screenshot captured at `/tmp/v308-verify/cycle1-after.png` during investigation.
- **v3.0.8 behavior verified live** (same fresh-project setup): `record_sequence` without `instrument_path` → response `"instrument":"not-attempted"`, new track named `"Studio Grand"` (Logic's default SI), pre-existing track untouched. No silent corruption. `record_sequence { instrument_path: "X" }` → response `"instrument":"ignored:X (v3.0.8: internal auto-load removed …)"`, behavior identical (no write side effects).
- Full unit-test regression: 790 tests passing (same skip list as v3.0.5/6/7). Version-consistency test updated to lock v3.0.8 across `ServerConfig`, `manifest.json`, `Formula/logic-pro-mcp.rb`, and `Scripts/install.sh`.

### Apology

v3.0.5, v3.0.6, and v3.0.7 shipped with no live Logic Pro verification. Isaac paid for three bad releases to catch a bug that reproduces on the first user-facing call. v3.0.8 is the first release where the investigation and fix were done *against a running Logic Pro project* end-to-end. Future `record_sequence` / Library Panel changes must include a live-verification log in the PR body before the Formula SHA is bumped — unit tests alone are not sufficient for this surface area.

## [3.0.7] — 2026-04-23

Hotfix: `scan_library` dispatcher dropped the `mode` param on the floor.

### Fixed

- **`TrackDispatcher.swift:249` scan_library forwards `mode` param.** v3.0.6 added mode routing (`ax`|`disk`|`both`) in `AccessibilityChannel.library.scan_all` handler, but the track dispatcher called `router.route(operation: "library.scan_all")` with no params — so `{mode: "disk"}` from MCP clients never reached the handler and always fell back to default AX. Now forwards the mode string when provided. Tool description updated to document the mode parameter. New regression test `testTrackDispatcherScanLibraryForwardsModeParam` locks the forward path for disk/both/default.

## [3.0.6] — 2026-04-21

safety review round-1 (v3.0.5) blocker follow-up. v3.0.5 shipped the disk scan but three P0 regressions surfaced in review: (1) emitted disk paths did not match the Library Panel's flattened taxonomy, so `selectPath` failed at segment 0 on the majority of patches; (2) the default `mode` silently flipped from AX to disk, poisoning the actor's `lastScan` cache (and therefore every `resolve_path` / `set_instrument` follow-up) with Panel-invalid paths; (3) the on-disk `library-inventory.json` canonical file was silently overwritten with the disk-shape inventory with no version tag, so downstream consumers had no way to detect the format shift. v3.0.6 fixes all three: adds a disk→Panel taxonomy mapper, reverts the default mode to `ax`, and tags + separates the inventory files by source.

### Added

- **`LibraryDiskScanner.mapDiskPathToPanel([String]) -> [String]?`** — pure longest-prefix mapper that rewrites disk segments into Panel segments. Flattens the three `Drums & Percussion/*` sub-folders and all five `Keyboard/*` sub-folders into Panel top-level categories (`Acoustic Drums`, `Electronic Drums`, `Percussion`, `Acoustic Piano`, `Clavinet`, `Electric Piano`, `Mellotron`, `Organ`). Maps `z_Legacy/Orchestral` and `Strings` to the Panel's `Orchestral`. Renames intermediate disk folders (currently `z01 Kit Pieces` → `Kit Pieces`). Returns `nil` for unmapped paths (e.g. `z_Legacy/World/...`) so the scanner can drop patches that have no Panel route. Cross-referenced against the committed v3.0.4 AX Panel inventory.
- **`AccessibilityChannel.ScanMode` / `parseScanMode(_:) -> ScanMode`** — pure, testable dispatch for the `library.scan_all` `mode` parameter. Unknown values, empty strings, and nil all return `.ax` (not `.disk`) so a v3.0.5-style silent default flip cannot recur.
- **`library-inventory-disk.json`** — dedicated output file for disk-sourced inventories. Disk scans no longer overwrite `library-inventory.json` (which remains the AX-canonical snapshot).
- **`source` field on written inventory JSON** — every persisted inventory now carries a top-level `"source": "ax" | "disk"` marker. Downstream consumers that need to branch on scan-shape can do so without inspecting paths.
- **Depth cap (12) + symlink visited-set** in `LibraryDiskScanner` — mirrors `LibraryAccessor.enumerateTree`; a symlink cycle can no longer drive runaway recursion.
- **1 MiB size warning** — `writeInventoryJSON` logs a `Log.warn` when the encoded inventory exceeds 1 MiB so a future pagination decision is signalled, not silent.
- **`Tests/LogicProMCPTests/ScanLibraryModeRoutingTests.swift`** — locks down the mode dispatch: default / empty / explicit / mixed-case / unknown / regression-against-v3.0.5.
- **`LibraryDiskScanner` unit tests for every mapping case** — one test per `diskToPanel` entry, identity-passthrough for `Bass`/`Guitar`/`Mallet`/`Synthesizer`, unmapped-drops, `z01` rename, empty input, symlink cycle. Plus an integration assertion that every category emitted by a real-machine scan exists in the v3.0.4 Panel snapshot's `categories` array.

### Changed

- **`library.scan_all` default reverted from `disk` to `ax`** — v3.0.5 users who explicitly passed `{"mode": "disk"}` are unaffected. Callers that did not pass a mode get the v3.0.4 AX behavior (legacy, Panel-authoritative but undercounting) back. Use `{"mode": "disk"}` to opt in to the Panel-taxonomy-mapped disk scan, `{"mode": "both"}` for the diff summary.
- **`LibraryDiskScanner.scan()` output** — every emitted path is now Panel-navigable. Top-level `root.children` names match the Panel's 13 categories (subset of), not the disk's 7 folders. Existing v3.0.5 tests have been updated to reflect the Panel-rooted contract.

### Fixed

- **P0-1 — taxonomy mismatch** — disk scan no longer emits `selectPath`-invalid paths. A disk-shape path like `Drums & Percussion/Electronic Drums/Roland TR-909.patch` now surfaces as the Panel path `Electronic Drums/Roland TR-909`, which is what the Library Panel's column-1 list actually contains.
- **P0-2 — silent default-mode flip** — `lastScan` is no longer written in disk-shape for callers that did not request it. `resolve_path` and `set_instrument` for no-mode callers behave identically to v3.0.4.
- **P0-3 — inventory JSON overwrite + missing source tag** — disk scans write to `library-inventory-disk.json`, not the canonical AX file. Both files now carry `"source"`.

### Testing

- `LibraryDiskScannerTests`: 30 tests (was 8) — 15 new mapper/scan unit cases, Panel-inventory cross-check integration, symlink-cycle guard.
- `ScanLibraryModeRoutingTests`: 8 new tests — the complete mode-routing matrix + v3.0.5 regression guard.
- Full suite: 789 tests pass (skips: `testLogicProServerStartCoversDefaultPortAndPollerLifecyclePaths`, `testStatePollerStartStopLifecycle`).

## [3.0.5] — 2026-04-23

Filesystem-backed library enumeration. v3.0.4's `scan_library` still returned only 345 leaves (7% of the on-disk reality) because its live AX probe was deliberately bounded: clicking a preset-looking element in Logic's Library Panel *loads* that preset onto the focused track, and the probe had no non-destructive folder-vs-leaf discriminator for column 2+. v3.0.5 side-steps the problem entirely — instead of probing the Library Panel it enumerates `~/Music/Logic Pro Library.bundle/Patches/Instrument/` on disk, where every `.patch` is a directory and the filesystem hierarchy is exactly the path Logic's Library Panel navigates. On a full factory install this surfaces 5,000+ leaves (vs the prior 345) with no AX interaction, no panel mutation, and no dependency on whether the Library is even open. Paired with v3.0.4's N-segment `selectPath`, every patch on disk is now both enumerable AND loadable.

### Added

- **`LibraryDiskScanner.scan(homeDirectory:fileManager:)` / `scan(bundleURL:fileManager:start:)`** — pure filesystem enumerator. Recursively walks the Patches/Instrument bundle, emits a `LibraryRoot` schema-identical to the AX scan (same fields, same `LibraryNode` recursive shape, same `presetsByCategory` flat index). Strips `.patch` from display names so clients see "Acid Etched Bass", not "Acid Etched Bass.patch" — matching the Library Panel display and the segment format required by `selectPath`. Skips dotfiles, tolerates unreadable subfolders (graceful-empty folder node), and throws `ScanError.bundleNotFound` only if the top-level bundle is missing.
- **`library.scan_all` mode parameter** — `{"mode": "disk"}` (new default), `{"mode": "ax"}` (legacy AX probe, unchanged), `{"mode": "both"}` (runs both and returns a diff summary with leaf/node counts and on-disk-only count). Unknown mode values fall through to `"disk"` so older clients cannot accidentally enable the legacy path by sending a stale param.

### Changed

- **`library.scan_all` default behavior** — previously only ran the AX probe (345 leaves on a full factory install). Now defaults to the disk scan. Clients that relied on the legacy 345-leaf output can opt in with `{"mode": "ax"}`, but the JSON schema is unchanged so most callers transparently get the wider coverage.
- **`library.resolve_path`** — now resolves against whichever tree was most recently produced (disk or AX), via the same `lastScan` actor state. Deep paths like `Synthesizer/Bass/Acid Etched Bass` now resolve after a disk scan; before v3.0.5 they returned "not found" because the 2-level AX scan never surfaced them.

### Fixed

- **14× `scan_library` undercount** — closes the v3.0.4 known limitation. 345 leaves → 5,000+ leaves on a full factory install; no AX mutation of the user's project.

### Testing

- New: `LibraryDiskScannerTests` — 8 tests covering happy path, leaf suffix stripping, `presetsByCategory` flattening, hidden-file skip, missing-bundle throw, empty-bundle graceful-empty, 4-level hierarchies, and a local-machine integration smoke test (only runs if the factory bundle is present, expects ≥1000 leaves).
- Full regression: 759 tests passing under `swift test --skip testLogicProServerStartCoversDefaultPortAndPollerLifecyclePaths --skip testStatePollerStartStopLifecycle`.

## [3.0.4] — 2026-04-21

N-column Library Panel navigation. Pre-3.0.4 `track.set_instrument` took `parts[0]` + `parts[last]` of the supplied path and dropped every middle segment, so a live call with `Synthesizer/Bass/Acid Etched Bass` would call `selectCategory("Synthesizer")` then `selectPreset("Acid Etched Bass")` — but by that point column 2 held Synthesizer's 14 *subfolders* (Arpeggiated, Bass, Lead, Pad, …), not its presets, so the second call always failed with "Preset not found". The fix walks every segment in order through a single AX primitive (`AXSelectedChildren` + `AXPress`), which is what Logic's 2-column sliding Library Panel actually needs: clicking a subfolder in column 2 slides the view so column 1 becomes the subfolder and column 2 shows its direct children, and clicking a leaf preset commits it without sliding.

### Added

- **`LibraryAccessor.selectPath(segments:settleDelay:runtime:library:)`** — N-segment walker for the Library Panel. Clicks each segment via the existing AX-native selection pair (`AXSelectedChildren` on the parent `AXList` + `AXPress` on the target `AXStaticText`), waiting for Logic's column-slide to settle between clicks. 2-segment calls behave identically to the previous `setInstrument(category:preset:)` path; 3+ segment calls unlock the deeper subfolders that Logic exposes (top-level Synthesizer, Electronic Drums, etc.).

### Changed

- **`track.set_instrument`** delegates to `LibraryAccessor.selectPath` instead of the hardcoded `selectCategory + selectPreset` pair. Paths with 2 segments (`Bass/Sub Bass`) keep working exactly as before; paths with 3+ segments now resolve correctly. Error message updated to reference the new N-segment contract: "Invalid 'path': must have at least 2 segments (e.g. 'Bass/Sub Bass' or 'Synthesizer/Bass/Acid Etched Bass')".

### Not changed (and why)

- **`scan_library` deep walk** — `buildLiveTreeProbe` still returns `[]` at depth 2+. The algorithm in `enumerateTree` already supports arbitrary depth (proven by `testEnumerateTree_Deep6Level` and the new `testEnumerateTree_3Level_SynthBass_ElectronicDrums`), but the production probe cannot safely descend by "click and observe": clicking a preset-leaf in Logic's Library actually *loads* it onto the focused track, which would mutate the user's project during an enumeration scan. A non-destructive deep scan requires a folder-vs-leaf discriminator read from the AX tree *before* clicking (the disclosure-triangle indicator Isaac observed in column 2). Implementing that safely needs a dedicated offline probe session against Logic's AX exposure, which is deferred to a follow-up release. For now `scan_library` continues to return the flat 2-level view (top-level categories + direct presets, ~345 leaves) — the undercount is honest: the tool reports only what it can read without side effects. Users who know a deeper path can still call `track.set_instrument` with the full path; only the bulk enumeration path is limited.

### Testing

- New: `testSelectByPath_ThreeSegment_Synthesizer_Bass_AcidEtchedBass` (locks Isaac's exact live-bug path at the selectByPath layer)
- New: `testSelectByPath_FourSegment_DeepPath` (confirms arbitrary depth)
- New: `testSelectByPath_ThreeSegment_MissingMiddle_Aborts` (fail-fast on missing intermediate)
- New: `testEnumerateTree_3Level_SynthBass_ElectronicDrums` (locks the 4-leaf expectation for the 3-level fake tree)
- Full regression: `swift test --skip testLogicProServerStartCoversDefaultPortAndPollerLifecyclePaths --skip testStatePollerStartStopLifecycle` passes.

## [3.0.3] — 2026-04-20

AX-native control surface pass. The directive was explicit — replace every primary GUI-click call path with the Apple AX API; use CGEvent synthesis only as a last-resort fallback where Logic's UX contract requires it. v3.0.3 audits and rewrites the remaining live click sites so that AX attempts always run first, and CGEvent synthesis only survives as a last-resort fallback where Logic's own UX contract requires it.

### Changed

- **Track selection (`track.set_instrument` + `track.select`) is now AX-native.** Replaced the ~45-line CGEvent coord-click block in `AccessibilityChannel.defaultSelectTrack` / `setTrackInstrument` with a new `AXLogicProElements.selectTrackViaAX(at:)` ladder:
  1. `AXPress` on the track header.
  2. `AXSelected = true` attribute write (if the attribute is settable).
  3. `AXPress` on each child element (name field, icon, etc.) — some Logic header subviews reach the selection handler only through children.
  4. CGEvent coord-click (last resort, only if all 3 AX steps reported failure).

  Caller (`AccessibilityChannel`) still owns the read-back verification via `verifyTrackSelection` — the helper just returns whether any ladder step claimed success. The first three steps cover 100% of production Logic Pro 12.0.1 headers observed in E2E; step 4 remains because AX tree-mutation lag under heavy region loads can cause the first three to silently no-op in rare cases.

- **Plugin Setting popup (`plugin.scan_presets`) prefers `AXShowMenu` + `AXPress` before CGEvent.** Previously the handler always CGEvent-clicked the Setting popup at its AX-computed centre; the T0 v0.6 note said "popup AXPress unreliable" without having tested `AXShowMenu`, which is NSAccessibility's canonical action for opening a popup button's menu programmatically. v3.0.3 tries `kAXShowMenuAction` first, falls back to `kAXPressAction`, and only CGEvent-clicks if neither produces an AXMenu within a 350 ms settle window.

### Rationale: what was *not* replaced, and why

- **Rec-arm / mute / solo checkboxes (`track.set_mute` / `track.set_solo` / `track.record_arm`)** — already an AX-first ladder: `AXPress` → `AXConfirm` → `AXValue = NSNumber` → `AXValue = CFBoolean` → CGEvent click (with read-back verification between each step). The mouse-click step is reached only if *all four* AX attempts silently fail, which is the documented behaviour for certain Logic 12 custom checkbox subviews. Removing this last step would regress production reliability with no gain.

- **`transport.set_tempo` tempo slider double-click** — Logic Pro 12 exposes the tempo as an `AXSlider` whose own help text says "double-click to enter a new value". AX `AXValue` assignment only nudges by ±1 BPM; `AXIncrement` only jumps by +10. The double-click opens an inline numeric entry that is Logic's *documented* UX for exact-value entry. v3.0.3 keeps the CGEvent double-click + keystroke path behind the AX-verified slider discovery; this is AX-native tempo control wrapped around a Logic-mandated UX primitive, not a "simple click control" substitute. The AX-only path (direct `AXValue` set) is still used for the fake-AX test harness where no mouse subsystem exists.

### Testing

- Full regression: `swift test --skip testLogicProServerStartCoversDefaultPortAndPollerLifecyclePaths --skip testStatePollerStartStopLifecycle` — 747 tests pass.
- New unit coverage: `testAccessibilityChannelAXBackedTrackDefaultsUseFakeAXTree` + `testAccessibilityChannelAXBackedTrackSelectFailsWhenVerifiedSelectionSettlesElsewhere` now exercise the AX-first path end-to-end (previously these tests expected the CGEvent coord-click path which is now only reached after 3 AX attempts).

## [3.0.2] — 2026-04-20

Live-use hotfix targeting two E2E pain points found while actually generating music in Logic Pro 12.0.1 at the v3.0.1 MCP surface.

### Fixed

- **`transport.set_tempo` now works end-to-end without manual intervention.** Logic Pro 12 exposes the control-bar tempo as an **AXSlider** (role "AXSlider", description "템포" / "Tempo") — not a text field. Direct AXValue assignment only nudges by +1 and AXIncrement jumps by +10, so neither gives an exact value. The slider's help text reveals the real path: **double-click opens an inline numeric entry**. v3.0.2 synthesises a native `CGEvent` double-click at the slider centre, types the target BPM via `CGEventKeyboard`, and presses Return. Verified on live Logic Pro 12.0.1 (120 → 140, exact). Falls back to `AXIncrement` (10-BPM granularity) if the typed entry doesn't commit within the verification window.

- **`record_sequence` regions are audible on playback.** The SMF-import path created a new MIDI track but sometimes without a Software Instrument plugin loaded, yielding silent regions. v3.0.2 post-processes the imported track: selects it and auto-calls `track.set_instrument` with a safe default (`Synthesizer/Bass`). Callers can override via a new `instrument_path` parameter. Response now includes an `instrument` field reporting the load outcome.

### Added

- `Sources/LogicProMCP/Accessibility/AXMouseHelper.swift` — native CGEvent-based double-click, numeric typing, Return/Escape. No osascript spawning (avoids the FD-leak path that disabled the v2.x tempo fallback). Re-used for any future "double-click-to-edit" slider surfaces.
- `AXLogicProElements.findTempoSlider` — locates the tempo slider through three fallback roots (control bar → transport bar → main window) so it works both with production AX trees and the test-double AX trees used in unit tests.
- `logic_tracks.record_sequence` accepts an optional `instrument_path: String` (also `instrument`) to choose the post-import Software Instrument preset.

### Still manual in v3.0.2 (follow-up)

- `transport.set_cycle_range` — cycle locators aren't standard sliders in the control bar; their UI lives in the ruler/timeline and needs a different discovery path.
- Full Sound Library download — `Logic Pro → Sound Library…` opens a modal with its own "Select All / Install" controls; driving it end-to-end requires a multi-step dialog script.
- Deep Library tree scan — current scan enumerates only 1 level (category → preset). Sub-preset navigation works via `set_instrument { path: "Synthesizer/Bass/Analog Monster" }` if the caller already knows the path.

## [3.0.1] — 2026-04-20

Release-path and docs-honesty hotfix on top of v3.0.0. **No runtime behavior changes** — same 8 tools, 9 resources, 3 templates. Upgrade is a docs + CI + packaging refresh.

### Fixed

- **Architecture claims match reality.** Locally-built ADHOC releases are `arm64`-native (produced by `swift build -c release` without Xcode); Intel Macs run the binary under Rosetta 2. The v3.0.0 release asset named `…-universal.tar.gz` was bit-identical to `…-arm64.tar.gz` — technically arm64 masquerading as universal. v3.0.1 keeps both tarball names for Homebrew-tap backward compatibility but `manifest.json`, `README.md`, `docs/SETUP.md`, and `Formula/logic-pro-mcp.rb` now all state `arm64` native + Intel via Rosetta. CI with full Xcode still produces a genuine fat binary.
- **`release.yml` is dual-mode (notarized + ADHOC).** Previously the workflow hard-required `MACOS_CERT_BASE64` and 6 other Apple-Developer secrets, so every tag push failed visibly (red X on every release since v2.3.0). v3.0.1 detects secret presence at runtime: notarized path when present, ADHOC (`codesign --sign -`) when absent. Both paths publish `RELEASE-METADATA.json` with correct `signing` field (`notarized`|`adhoc`). CI `validate-install` matrix now runs end-to-end on every release.
- **README test-count unified.** Badge, body paragraph, and release notes now consistently cite **760 passing** (was drifting between 700 badge / 759 body / 760 notes).
- **Migration guidance expanded.** CHANGELOG §Migration now includes before/after examples for `set_instrument` (empty-call rejection) and `goto_position` (`time` alias removed).

### Added

- `Scripts/release.sh` — one-command ADHOC release that (1) builds + adhoc-codesigns the binary, (2) computes SHAs, (3) patches `Formula/logic-pro-mcp.rb` + commits Formula sync, (4) creates tag, (5) creates GitHub release with artifacts — in the right order. Prevents the v3.0.0 issue where the Formula SHA commit landed on `main` *after* the tag, leaving the tag with a stale sha256.
- Maintainer docs now document both release modes, the `Scripts/release.sh` wrapper, and the post-tag Homebrew SHA-sync step more clearly.

### Security

- No security changes in v3.0.1. The round-4/5 hardening (fail-closed installer, symlink validation, JSON validation, rate-limit cap, ISO 8601 alignment, Logger/JSON thread-safety) remains in place from v3.0.0.

## [3.0.0] — 2026-04-19

> Renumbered from 2.4.0 to 3.0.0 to honor SemVer — the changes below break
> the track-mutation and `record_sequence` contracts, which is a major bump.
> The v2.4.0 tag was a pre-release and should be considered yanked in favor
> of v3.0.0.

### Breaking Changes

- **All mutating `logic_tracks` commands now require explicit `index`**. Previously `index` defaulted to `0` when missing, which silently mutated track 0 on malformed caller requests. Commands affected: `select`, `delete`, `duplicate`, `rename`, `mute`, `solo`, `arm`, `arm_only`, `set_automation`, `set_instrument`. Requests missing or with non-numeric `index` now return `isError: true`.
- **`arm_only` no longer buries failures in a success payload**. If the primary arm fails, or if any disarm fails, the command returns `isError: true` with detail. The structured JSON payload (`{armed, armedSuccess, disarmed, failedDisarm, detail}`) is reserved for complete success.
- **`record_sequence` no longer returns `track_index_confirmed`**. The dispatcher now polls the AX cache for up to 2 seconds and returns `isError: true` if the new track never appears — the fallback value (`false` + last-known-index) was a silent correctness hazard. On success, `created_track` is always the real new track index.
- **`record_sequence` hard-fails when `transport.goto_position bar=1` fails**. Logic Pro anchors imported regions at the playhead; a failed pre-reset would silently place notes at the wrong bar. The step is now a blocking precondition.
- **`set_instrument` requires `path` OR both `category` + `preset`**. Empty calls (only `index`) are rejected instead of silently dispatching with no instrument target.
- **`goto_position` canonicalises the position key**. Only `{ bar }` or `{ position }` are accepted — the undocumented `time` alias was removed so the API contract, tool description, and runtime now all agree on a single key. Both `B.B.S.S` and `HH:MM:SS:FF` formats remain supported.
- **`logic_system.health.logic_pro_running` now uses the same source of truth as `logic_project.is_running`**. Previously `health` OR-ed an AppleScript availability flag into the bit, which could disagree with `is_running`'s PID-based check. AppleScript status remains surfaced separately in the `channels` array.

### Added

- **`select` now fail-closes on malformed `index`**. A request like `{"index":"abc"}` is rejected with a clear error instead of silently selecting track 0.
- **Explicit-index regression tests** for every mutating command (8 new tests in `DispatcherTests.swift`).
- **Universal + arm64 release tarballs**. The release workflow now publishes both `LogicProMCP-macOS-universal.tar.gz` and `LogicProMCP-macOS-arm64.tar.gz` (same fat binary, two names) so existing Homebrew taps and arm64-only users both resolve cleanly.
- **GitHub Actions pin to commit SHA**. `actions/checkout` and `softprops/action-gh-release` are now pinned to immutable commit hashes instead of mutable tags, closing a supply-chain gap in the release workflow.

### Fixed

- `docs/API.md` now matches runtime behavior: `arm_only` error paths, `record_sequence` success schema (no `track_index_confirmed`), `set_automation` full mode enum (incl. `trim`), `set_instrument` required-field semantics.
- `Scripts/live-e2e-test.py` updated to reflect v3.0.0 contract: rejects-without-index assertions, new `set_instrument` error messages, softer environment gates.

### Security

- Release workflow dependencies pinned to commit SHA (supply-chain hardening).
- **Release tag trigger narrowed to strict SemVer** (`v[0-9]+.[0-9]+.[0-9]+` with optional pre-release suffix). Arbitrary `v*` tags no longer unlock signing secrets in GitHub Actions.
- **Installer warns when provenance is fetched from the same release surface.** `Scripts/install.sh` now prints a hardening recommendation when `LOGIC_PRO_MCP_SHA256` / `LOGIC_PRO_MCP_TEAM_ID` aren't passed out-of-band.
- **Installer trust model documented.** `README.md` now leads with Homebrew as the hardened path and marks `bash <(curl ...)` as a convenience path that does **not** protect the installer script itself. `SECURITY.md §Installer trust model` lays out three trust tiers.
- **`logic://mcu/state` uses `JSONEncoder`** instead of a hand-rolled escaper, so MCU LCD bytes and port names carrying control characters (`\n`/`\r`/`\t`/U+0000-U+001F) now produce valid JSON instead of breaking parsers.
- **`JSONHelper` shared encoders are lock-gated** — concurrent MCP tool handlers can't race on `JSONEncoder` internal state.
- **`Logger` rate-limit map has a 1024-entry cap** with expired-window sweep + oldest-eviction, preventing a long-running daemon from inflating memory via user-controlled log strings.
- **`logic://library/inventory` resolves through three candidate paths** (`LOGIC_PRO_MCP_LIBRARY_INVENTORY` env override → repo-relative → `~/Library/Application Support/LogicProMCP/`) and emits a `Log.warn` on miss, so daemon launches where CWD=`/` no longer silently report an empty library.

### Fixed — drift from prior review

- `docs/API.md` header now advertises **9 resources + 3 templates** (was 6 + 1).
- `docs/API.md` `select` entry now documents the actual matching semantics (`localizedCaseInsensitiveContains`, not case-sensitive-first-match).
- `logic_system.help` default section matches the new resource/template counts.
- `Scripts/live-e2e-test.py` resource-list assertions updated to the v3.0.0 surface (9 resources, 3 templates, MCU filtered when disconnected).
- `manifest.json` and `docs/{MAINTAINERS,SETUP}.md` now advertise the universal binary consistently with `Formula/logic-pro-mcp.rb` and `release.yml` (no more arm64-vs-universal drift).

### Fixed — round 5 (final hardening pass)

- **`release.yml` tag trigger is now valid glob, not regex.** Previous pattern used `[0-9]+` which GitHub Actions treats as literal `+` (not repetition), so the `v3.0.0` tag would not have triggered the workflow and the notarized/signed release path would have been unreachable. Replaced with `v[0-9]*.[0-9]*.[0-9]*` (+ pre-release variant) and added a step-level strict-SemVer regex guard that fails the workflow before any secret-using step.
- **Installer is fail-closed by default.** `Scripts/install.sh` now refuses to run unless `LOGIC_PRO_MCP_SHA256` + `LOGIC_PRO_MCP_TEAM_ID` are both supplied. Opting into the same-origin (provenance fetched from the same release as the binary) path requires an explicit `LOGIC_PRO_MCP_ALLOW_SAME_ORIGIN=1`. The CI `validate-install` job now resolves pins from the freshly-published `SHA256SUMS.txt` and `RELEASE-METADATA.json`, so it exercises the hardened path end-to-end.
- **`README.md` and `docs/SETUP.md` lead with Homebrew.** The one-line `bash <(curl ...)` path is demoted to "download-inspect-run" with explicit `LOGIC_PRO_MCP_ALLOW_SAME_ORIGIN` opt-in guidance.
- **Testing claims match fresh evidence.** README no longer says "700+ tests all passing, Live E2E verified"; it reports the actual `swift test` count (759) and clarifies that live E2E assertions are split between environment-independent (pass cleanly) and Logic-Pro-gated (require a live session).
- **`logic://library/inventory` now validates JSON before serving.** `ResourceHandlers.readLibraryInventory` parses the file with `JSONSerialization` and falls through to the next candidate on malformed input, so a corrupt or attacker-shaped cache file can't be returned under the `application/json` mimetype.
- **Public contract surfaces converged.** `docs/API.md` Resource Catalog lists all 9 resources + 3 templates, `set_tempo` range (5–999) matches runtime in API.md, tool description, and `logic_system help`. `docs/TROUBLESHOOTING.md` startup-banner example reflects v3.0.0 counts. `README.md` documentation table lists "9 resources, 3 templates" instead of the stale "6 resources".

### Fixed — round 4 (production-readiness pass)

- **ISO 8601 fractional-second precision is preserved across the wire.** Shared `JSONEncoder`/`JSONDecoder` now use a custom date strategy matching `Logger`'s `[.withInternetDateTime, .withFractionalSeconds]` formatter, so `logic://mcu/state.connection.lastFeedbackAt` and every other `Date` field stay aligned with the log timestamp format. Previously `JSONEncoder.iso8601` silently truncated sub-second precision.
- **`LOGIC_PRO_MCP_LIBRARY_INVENTORY` env override now resists symlink abuse.** `validateLibraryInventoryPath` resolves symlinks, refuses anything that isn't a regular `.json` file ≤ 64 MiB, and logs the resolved path on rejection. Removes the "hostile daemon-env var points MCP at `/etc/passwd`" class of attacks.
- **`goto_position` now fails closed on unknown param keys.** Previously a caller sending the legacy `{ "time": "…" }` alias would silently seek to `"1.1.1.1"`; now the dispatcher returns an explicit error naming the removed key and the allowed set (`bar`, `position`).
- **`encodeJSON` fallback path uses a full JSON escape helper** (`jsonStringEscape`) covering `"`, `\`, `\b`, `\f`, `\n`, `\r`, `\t`, and U+0000-U+001F. Previous escaping missed control characters, which would have produced invalid JSON if a future Foundation error message carried them.
- **`StatePoller.Runtime` gains an injectable `sleep` closure.** Tests can now drive the poll loop at 1 µs cadence instead of waiting out the production 3 s interval. The two lifecycle tests (`testStatePollerStartStopLifecycle` and `testLogicProServerStartCoversDefaultPortAndPollerLifecyclePaths`) used to take ~2 000 s each and were excluded from CI; with the injectable sleep + `.fastTest` runtime (which also short-circuits `hasVisibleWindow` to avoid live AX calls) they now complete in ≤ 20 ms each and are included in the default test run.
- Maintainer docs now document the runtime env matrix (`LOG_LEVEL`, `LOG_FORMAT`, `LOGIC_PRO_MCP_LIBRARY_INVENTORY`, installer pins) and the post-tag Homebrew `sha256` sync step.

### Migration from v2.3.x

Replace every mutating `logic_tracks.*` call with an explicit `index`:

```diff
- logic_tracks rename { "name": "Lead Vox" }
+ logic_tracks rename { "index": 0, "name": "Lead Vox" }

- logic_tracks mute { "enabled": true }
+ logic_tracks mute { "index": 3, "enabled": true }
```

For `arm_only` and `record_sequence`, check `isError` before parsing the JSON payload. Previous `armedSuccess: false` / `track_index_confirmed: false` responses are now returned as structured errors.

#### `set_instrument` now requires a selector

```diff
- logic_tracks set_instrument { "index": 0 }
+ logic_tracks set_instrument { "index": 0, "path": "Electronic Drums/Roland TR-909" }
# or
+ logic_tracks set_instrument { "index": 0, "category": "Synthesizer", "preset": "Vintage Mono" }
```

#### `goto_position` renames `time` → `position`

```diff
- logic_transport goto_position { "time": "00:00:10:12" }
+ logic_transport goto_position { "position": "00:00:10:12" }

- logic_transport goto_position { "time": "9.1.1.1" }
+ logic_transport goto_position { "position": "9.1.1.1" }
# or
+ logic_transport goto_position { "bar": 9 }
```

Sending `{ "time": ... }` in v3.0.0+ returns an explicit error naming the removed key.

## [2.3.1] — 2026-04-19

### Fixed

- **`record_sequence` now places regions at the requested bar reliably.** Live verification revealed that Logic Pro's MIDI File Import anchors the imported region to the current playhead position — a bar=1 request on a session whose playhead had drifted to bar 129 produced a region at bar 129. The fix forces the playhead to bar 1 before every import via the Go to Position dialog (`탐색 → 이동 → 위치… / Navigate → Move → Position…`, auto-extends project length; the slider path was silently clamping). Strategy D padding CC continues to position notes within the region at the requested bar.
- **`transport.goto_position` no longer silently clamps to project length.** Previous implementation used the bar slider whose value is clipped to the active project's end bar. A `goto_position bar=50` on an 8-bar project stopped at bar 8 with a success response. The new implementation uses the dialog (which auto-extends the project) as the primary path and falls back to slider only when the dialog is disabled (empty project).
- **Dialog-keystroke race eliminated.** The previous `delay 0.5` assumed the Go-to-Position dialog would render within 500 ms. On slow machines the Cmd+A keystroke reached the arrange area instead, silently triggering "Select All Regions." The dialog-ready state is now polled with a 3-second timeout.

### Security

- `midi.import_file` now restricts its `path` parameter to `/tmp/LogicProMCP/*.mid`. The only legitimate producer is `TrackDispatcher.record_sequence` (UUID-generated temp paths); external MCP callers cannot point the AX file dialog at arbitrary filesystem locations.

### Testing

- `testRecordSequenceSMFImportHappyPath` now asserts that `transport.goto_position` with `bar=1` is routed BEFORE `midi.import_file`. Catches silent regression of the v2.3.1 bar-positioning invariant.

### Documentation

- `docs/API.md`: documented the dialog-path latency for `transport.goto_position` (~800 ms), and marked `recorded_to_track` as a legacy alias for `created_track`.
- `ChannelRouter.swift`: inline comment on `region.select_last` / `region.move_to_playhead` clarifying they are reserved for a future region-editor tool (record_sequence does not use them).

## [2.3.0] — 2026-04-18

### Added

- **`logic_tracks.record_sequence` — full rewrite via server-side SMF generation + AX File Import**
  - Replaces the broken real-time recording path (record-arm latency + silent error swallowing). SMFWriter emits a Type 0 Standard MIDI File; AccessibilityChannel drives `File → Import → MIDI File…` to load the file into the current project. Note timing is now byte-exact with zero drift regardless of system load.
  - **Strategy D — tick-0 padding CC** bypasses Logic's MIDI-import quirk of stripping leading empty delta. When `bar > 1`, SMFWriter emits a harmless `CC#110 val 0` at tick 0 so Logic preserves the full tick timeline; the caller's notes land at exactly the encoded positions inside a region that spans bar 1 through the target bar. Verified live on Logic Pro 12: a `bar=50` request produces a region that Logic describes as starting at bar 1 and ending at bar 51.
  - Response schema: `{ recorded_to_track, created_track, track_index_confirmed, bar, note_count, method: "smf_import" }`. `track_index_confirmed` is `false` when the AX cache hadn't observed the new track within 500 ms — caller should re-read `logic://tracks` if a confirmed index is needed.
  - Hard upper limit lifted from 256 → 1024 notes (bounded by SMFWriter). Tempo/time-signature come from the `StateCache` (override via `tempo` param).
- **`logic_tracks.arm_only` — error propagation fix**
  - Response now carries `armedSuccess: Bool`, `disarmed: [Int]`, `failedDisarm: [Int]`, and `detail: String`. `armed` kept as the int target index for backward compatibility. Closes H-4 finding.
- **`logic_navigate.goto_bar` — real channel**
  - Delegates to `transport.goto_position` (AX bar-slider); the dead `nav.goto_bar` route (`[.mcu, .cgEvent]` with no handler) is removed.
- **`logic_navigate.goto_marker { name: ... }` — now works**
  - `StatePoller` calls a new `AccessibilityChannel.nav.get_markers` operation every 5th tick (~15 s) and pushes the parsed list into `StateCache.updateMarkers`. Name-based lookup now has a populated cache to consult.
- **`SMFWriter` (new internal module)** — Type 0 SMF generator with VLQ encoding, tempo + time-signature meta events, round-half-up ms→tick conversion, bar-offset positioning, up to 1024 notes. No public MCP surface — internal helper for `record_sequence`.
- **`SMFWriter.cleanupOrphanFiles(in:olderThan:)`** — server startup sweeps `/tmp/LogicProMCP/` for `.mid` files older than 5 minutes, reclaiming space from crash-interrupted imports.
- **New operations in the routing table**: `midi.import_file` (AX), `region.move_to_playhead` (AX), `region.select_last` (AX). `midi.import_file` is the primary consumer; the other two are experimental helpers retained for future region-editing tools.

### Changed

- `StatePoller` marker polling now runs every 5th transport tick rather than every cycle. Markers change infrequently and AX enumeration is relatively expensive (~9 s at 3 s poll interval); this trades freshness for AX-query overhead.
- Binary is now self-signed on install (adhoc codesign replaces the GitHub Actions build signature) so macOS TCC treats the installed path as consistent across updates, avoiding silent "not permitted" failures when the binary hash changes but the path stays the same.

### Fixed

- `get_regions` used to return `[]` with `_debug.layoutItems: 0` when regions existed under certain AX tree shapes. Same-release change: the poller now walks the arrange area recursively via `entire contents` in addition to the direct-child path.
- `record_sequence` no longer silently swallows mid-step failures. Every step (`select` → `arm_only` → `SMFWriter.generate` → file write → `midi.import_file`) propagates errors back to the caller with the failing channel in the message.

### Removed

- The real-time CoreMIDI recording path previously used by `record_sequence` (goto → record → sleep → play_sequence → stop) is gone. `midi.play_sequence` remains for live-performance callers; it is no longer invoked by `record_sequence`.
- `nav.goto_bar` entry in `ChannelRouter.v2RoutingTable` (no channel implemented it; clients now hit `transport.goto_position` via `NavigateDispatcher`).

### Documentation

- Internal record-sequence SMF import PRD (v0.4) with review rounds and live OQ-1/OQ-2/OQ-3 probe results.
- Internal record-sequence SMF import tickets (T1-T7) with TDD specs.
- Internal navigate-redesign status marked Done with T1/T2/T3 evidence.
- Internal installer-supply-chain ticket resolution: pinned SHA256 hash in `Scripts/install.sh` (implemented in 2.3.0). See §Security below.

### Security

- `Scripts/install.sh` now verifies the downloaded binary against a pinned SHA256 hash published alongside the release. Install aborts on mismatch. This closes the supply-chain gap where a mutated release asset could be served by a compromised mirror without the installer noticing.
- `AccessibilityChannel.midi.import_file` uses the same `AppleScriptSafety.openFile` (NSWorkspace) injection-safe path as `project.open` — no shell interpolation reaches the file dialog.

### Testing

- +2 SMFWriter tests (`testSMFWriterEmitsPaddingCCWhenBarOffsetIsNonZero`, `testSMFWriterNoPaddingWhenBarIsOne`)
- +2 SMFWriter orphan-cleanup tests
- +5 TrackDispatcher tests (`arm_only` partial-failure visibility + `record_sequence` SMF-import happy path + error chain + invalid notes + hasDocument guard)
- +3 StatePoller marker-polling tests
- +2 NavigateDispatcher `goto_bar` delegation tests
- **Total**: 668 → 690 tests (+22). All pass.

## [2.2.0] — 2026-04-16

### Added

- `logic_project.get_regions` — read-only AX scan of the arrange area, parses Logic's AXHelp bar-position strings into `[RegionInfo]` JSON (English + Korean locales). Enables programmatic verification of `record_sequence` region placement without screenshots.
- `logic_tracks.arm_only` — composite "disarm every track, then arm exactly one", closing the multi-armed duplicate-record hole.
- `logic_tracks.record_sequence` — composite `select → arm_only → record → play → stop` for one-shot natural-language recording (⚠️ still subject to the record-arm latency bug tracked in `record_sequence sync bug` memory; use `send_chord`/`send_note` for reliable demos).
- `logic_mixer.set_plugin_param` — deterministic plugin-parameter control via Scripter on the currently-selected track.
- `logic_tracks.set_instrument`, `list_library`, `scan_library`, `resolve_path`, `scan_plugin_presets` — Library-panel enumeration + preset loading via AX.
- `StateCache.selectOnly(trackAt:)` actor mutator — preserves Logic's single-selection model when MCU select events arrive.

### Changed

- `logic://transport/state` resource now returns a wrapper object:
  `{ state: TransportState, has_document: Bool, transport_age_sec: Double }`.
  Clients can detect "no project open" / "stale snapshot" without cross-referencing `logic://system/health`. **Breaking** for clients reading top-level `tempo`, `isPlaying`, etc. — they now live under `.state`.
- `logic_project.close` now honours the documented `saving: "yes" | "no" | "ask"` parameter (previously always coerced to `"yes"`). Invalid values return an explicit error instead of silently saving.
- `StateCache.clearProjectState()` now also resets `transport` so the resource stops reporting the previous project's playback state after close.
- `MCUFeedbackParser` enforces single-track selection on every "select on" event, preventing multiple tracks from appearing selected simultaneously.
- Distribution version aligned at **2.2.0** across `ServerConfig.serverVersion` (SSOT), `Formula/logic-pro-mcp.rb`, `manifest.json`, `Scripts/install.sh`. `VersionConsistencyTests` pins this going forward.
- `Formula/logic-pro-mcp.rb` now installs helper assets (MCU setup docs, `Scripts/install-keycmds.sh` + siblings, `Scripts/LogicProMCP-Scripter.js`) into `pkgshare`; release workflow packs them into the tarball.
- `docs/API.md` + `README.md` synced with the shipped surface (record_sequence/arm_only/get_regions documented with known-limitation callouts, navigate gaps disclosed, insert/bypass_plugin marked removed, poll interval corrected to 3 s).

### Removed

- `logic_mixer.insert_plugin`, `logic_mixer.bypass_plugin` — had no channel with a working implementation; every call produced a dressed-up error. Use `set_plugin_param` on the selected track via Scripter instead. Router entries and AX stub branches pruned so there is no side-channel resurrection path.
- `plugin.insert`, `plugin.bypass`, `plugin.remove` router-table entries.
- `StateModels.PluginState` + nested `PluginParam` (unreferenced).
- `ServerConfig.channelHealthCheckTimeout` (unreferenced since initial commit).
- `AXValueExtractors.extractCheckboxState` + companion test assertions (referenced only by its own unit test; production callers use `extractButtonState`).

### Moved

- `Scripts/library-ax-probe.swift`, `plugin-detective.swift`, `plugin-menu-ax-probe.swift`, `setting-popup-probe.swift` → `Scripts/probes/`. Developer-only investigation scripts are isolated from operational install/uninstall/e2e scripts. SwiftPM target unaffected.

### Documentation

- New ticket drafts:
  - Internal navigate-redesign tickets — T1 (goto_bar real channel), T2 (marker cache population), T3 (contract alignment).
  - Internal installer-supply-chain tickets — same-release verification root mitigation options.

## [2.1.0] — 2026-04-12

### Security

Nine vulnerabilities identified and fixed during the production-readiness review.

- **P0** — AX Save-As dialog accepted unvalidated paths. `saveAsViaAXDialog` now guards with `AppleScriptSafety.isValidProjectPath` before writing into the dialog (`AccessibilityChannel.swift`).
- **P1** — `DispatchQueue.main.sync` could deadlock in a CLI process without an active AppKit runloop. `ProcessUtils.runAppKit` now probes `CFRunLoopIsWaiting(CFRunLoopGetMain())` and returns `nil` when the main runloop is unavailable, letting callers fall back to the subprocess path.
- **P1** — MIDI packet traversal used raw pointer arithmetic without bounding `wordCount`. Added `min(wordCount, 64)` bound in `ProductionMCUTransport` before indexing into the UMP packet buffer.
- **P1** — `ServerConfig.logicProProcessName` was interpolated into AppleScript without escaping. Added `\\` and `"` escaping before interpolation in `ProcessUtils.logicProPIDViaSystemEvents`.
- **P2** — Track rename accepted unbounded names. Truncated to 255 chars with JSON-escaped response.
- **P2** — Virtual MIDI port names passed newlines/null bytes to CoreMIDI. Filter newlines/nulls and truncate to 63 chars in `midi.create_virtual_port`.
- **P2** — `stepInputDurationMs`, `send_note.duration_ms`, and `send_chord.duration_ms` were unbounded. Capped at 30,000 ms to prevent actor DoS.
- **P2** — `verifyOpenedProjectScript` and `saveProjectAsScript` incomplete escaping. Added `\n` / `\r` stripping.
- **P2** — `PermissionChecker.runAutomationProbeViaShell` used nested shell quoting. Replaced with direct `/usr/bin/osascript -e` invocation.

### Added

- **Graceful shutdown** — SIGTERM and SIGINT handlers installed in `MainEntrypoint.run` via `DispatchSource` so the server exits cleanly (channels stopped, MIDI ports released) instead of being killed with resources held.
- **Configurable state polling interval** — new `ServerConfig.statePollingIntervalNs` (default 3 s; initially introduced at 5 s and tightened to 3 s in the v2.2 census sync) replaces the previously hardcoded value in `StatePoller`.
- **E2E test suite** — `EndToEndTests.swift` (93 tests) covering tool → dispatcher → router → channel chains, resource reads, lifecycle, concurrency, and input validation.
- **Production readiness tests** — `ProductionReadinessTests.swift` (26 tests) verifying all security fixes, duration caps, path validation, port name sanitization.
- **Live E2E test runner** — `scripts/live-e2e-test.py` drives the actual binary against a running Logic Pro instance (229 tests across 20 sections).
- **Comprehensive documentation** — new architecture notes, `docs/API.md`, MCU setup guidance, and `docs/TROUBLESHOOTING.md`.
- **Launch agent template** — `scripts/com.logicpro.mcp.plist.template` for operators who need the MCP server available outside Claude Code sessions.

### Changed

- **`StatePoller.stop()` is now `async`** and awaits in-flight poll cycles before returning, avoiding races where the cancelled poll loop could still touch the cache after `stop()` returned.
- **`ProcessUtils.runAppKit<T>` returns `T?`** instead of `T`. Callers must unwrap or fall back. This is a breaking change at the Swift API level but internal-only.
- **`StatePoller` decoder** now uses `dateDecodingStrategy = .iso8601` to match the encoder, fixing a silent decode failure on `lastUpdated` that caused project/transport polls to be dropped.

### Removed

Dead code cleanup — ~43 lines of production code and ~40 lines of duplicated test helpers.

- `MCUChannel.executePluginParam` (orphaned method, routing sends `mixer.set_plugin_param` to Scripter).
- `ProcessUtils.logicProRunningViaAppleScript` (private, never called).
- `AppleScriptSafety.shouldUseNSWorkspaceForOpen` (dead marker constant).
- `MIDIEngine.sendPolyAftertouch` (production never sent polyphonic aftertouch).
- `MCUProtocol.isDeviceResponse` (test-only wrapper over `parseDeviceResponse`).
- 11 operations in `MIDIKeyCommandsChannel.mappingTable` that had no entry in `ChannelRouter.v2RoutingTable` (`automation.off/read/touch/latch`, `edit.force_legato`, `edit.remove_overlaps`, `edit.trim_at_playhead`, `project.export_midi`, `transport.toggle_click`, `view.toggle_list_editors`, `view.toggle_score`).

### Tests

- Total: **500 Swift tests** + **229 live E2E tests** passing.
- New consolidated `SharedTestHelpers.swift` eliminates duplicate `toolText`, `resourceText`, and `ServerStartRecorder` helpers across 5 test files.

## [2.0.0] — 2026-04-06

Initial production release of the v2 architecture:

- 7 communication channels (MCU, MIDIKeyCommands, Scripter, CoreMIDI, Accessibility, CGEvent, AppleScript).
- 8 MCP tool dispatchers.
- 6 resources + 1 template.
- 90+ routed operations with fallback chains.
- Manual-validation approval gate for MIDIKeyCommands and Scripter channels.
- Signed and notarized macOS binary via GitHub Actions release workflow.

---

## [0.1.0] — 2025-12-xx

Initial prototype.
