import importlib.util
import json
import pathlib
import unittest

spec = importlib.util.spec_from_file_location(
    "locale_coverage", pathlib.Path(__file__).with_name("check-locale-policy-coverage.py"))
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)

spec = importlib.util.spec_from_file_location(
    "proposer", pathlib.Path(guard.REPO) / "Scripts/observations/locale-propose.py")
proposer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proposer)


def expected_currency(entry, locale):
    """A reading is current while its record was taken on the declared Logic. A version step makes
    it superseded without making it wrong, so the record decides and not the day of this test."""
    docs = pathlib.Path(guard.REPO) / "docs"
    declared = json.loads((docs / "locale/ui-labels.json").read_text())["logic"]
    record = (entry.get("coverage_records", {}).get(locale)
              or next(v["record"] for v in entry["provenance"].values() if v["locale"] == locale))
    host = json.loads((docs / "observations" / f"{record}.json").read_text())["host"]
    same = (host["version"], host["build"]) == (declared["version"], declared["build"])
    return "current" if same else "superseded"


class PolicyCoverage(unittest.TestCase):
    def test_scoped_menu_reads_in_compressor_and_mixer(self):
        root = pathlib.Path(guard.REPO) / "docs"
        labels = root / "locale/ui-labels.json"
        policy = json.loads(labels.read_text())["labels"]
        for locale in ("ko-KR", "en-US"):
            with self.subTest(locale=locale):
                record = f"2026-12-16-{locale}-scoped-menu-reads"
                evidence = json.loads((root / "observations/evidence" / f"{record}.json").read_text())
                self.assertEqual(evidence["host"]["locale"], locale)
                paths = evidence["application"]
                self.assertEqual(set(paths), {
                    "newProjectMenuItem", "exportMenuItem", "importMenuItem", "editMenuBar",
                    "navigateMenuBar", "trackMenuBar", "viewMenuBar", "goToMenuItem", "moveMenuItem",
                    "deleteTrackMenuItem", "controlSurfaceSetupMenuItem", "controlSurfaceSettingsMenuItem",
                    *(f"sortTracksBy{key}MenuItem" for key in (
                        "AudioChannel", "CreationDate", "InstrumentName", "MIDIChannel", "OutputChannel")),
                })
                for key, reading in paths.items():
                    self.assertEqual(reading["path"][-1], key)
                    shared = locale == "ko-KR" and key in (
                        "controlSurfaceSetupMenuItem", "controlSurfaceSettingsMenuItem")
                    expected = [1] * len(reading["path"])
                    if shared:
                        expected[-1] = 2
                    self.assertEqual(reading["counts"], expected, key)
                    self.assertEqual(reading["unique"], not shared, key)
                mixer = evidence["mixer"]
                self.assertEqual(mixer["mixerScrollToOutputsMenuItem"]["counts"], [1, 1])
                for key in ("sliderVolumeHint", "sliderPanHint"):
                    self.assertEqual(len(mixer[key]["indices"]), 1)
                self.assertNotEqual(mixer["sliderVolumeHint"]["indices"], mixer["sliderPanHint"]["indices"])
                no_input, = mixer["noInputMenuLabel"]["matches"]
                entry = policy["noInputMenuLabel"]
                self.assertIn(no_input, [entry["canonical"], *entry["variants"]])

                self.assert_compressor_view(labels, policy, locale, record, evidence)

    def test_localized_compressor_view(self):
        root = pathlib.Path(guard.REPO) / "docs"
        labels = root / "locale/ui-labels.json"
        policy = json.loads(labels.read_text())["labels"]
        for locale in ("de-DE", "fr-FR", "it-IT", "es-ES", "ja-JP", "pt-BR", "zh-CN", "zh-TW"):
            with self.subTest(locale=locale):
                record = f"2026-12-16-{locale}-compressor-view"
                evidence = json.loads((root / "observations/evidence" / f"{record}.json").read_text())
                self.assertEqual(evidence["host"]["locale"], locale)
                self.assert_compressor_view(labels, policy, locale, record, evidence)

    def assert_compressor_view(self, labels, policy, locale, record, evidence):
        self.assertEqual(len(evidence["census"]), 3)
        rows = evidence["census"]
        button, = [r for r in rows if r["role"] == "AXMenuButton"]
        titles = [r["title"] for r in rows if r["role"] == "AXMenuItem"]
        observation = pathlib.Path(guard.REPO) / "docs/observations" / f"{record}.json"
        document = json.loads(observation.read_text())
        # Logic 13.0.1 ships another value for this one row, so the 13.0 record says so in place of citing it.
        changed = {"2026-12-16-zh-TW-compressor-view": {"控制"}}.get(record, set())
        for text in changed:
            self.assertTrue(any(text in limit for limit in document["limits"]), text)
        self.assertEqual([s.casefold() for s in [button["description"], *titles] if s not in changed],
                         [c["value"].casefold() for c in document["canon"]])
        for item in rows:
            if item["role"] == "AXMenuItem":
                self.assertEqual(item["path"], button["path"] + "/AXMenu/AXMenuItem")
        self.assertTrue(evidence["editor_closed"] and evidence["view_restored"])
        self.assertTrue(evidence["view_menus"])
        for menu in evidence["view_menus"]:
            for item in rows:
                if item["role"] == "AXMenuItem":
                    self.assertEqual(menu.count(item["title"]), 1)
        samples = rows + [dict(r, surface="arrange.menus") for r in rows]
        samples.extend(dict(r, path="AXWindow[Compressor]/AXMenu/AXMenuItem")
                       for r in rows if r["role"] == "AXMenuItem")
        hits = proposer.proposals_for(dict(evidence, census=samples), labels)[2]
        for name in ("pluginWindowViewSwitcher", "pluginWindowControlsViewMenuItem",
                     "pluginWindowEditorViewMenuItem"):
            self.assertEqual(len(hits.get(name, [])), 1, name)
            hit = hits[name][0]
            self.assertEqual(hit["surface"], "plugin.window")
            entry = policy[name]
            self.assertEqual(entry.get("coverage_currency", {}).get(locale), expected_currency(entry, locale), name)
            cited = (entry.get("coverage_records", {}).get(locale)
                     or entry["provenance"][hit["string"]]["record"])
            self.assertEqual(cited, record)
    def test_mixer_name_matches_the_owner_of_both_modes_and_strips(self):
        root = pathlib.Path(guard.REPO) / "docs"
        labels = root / "locale/ui-labels.json"
        policy = json.loads(labels.read_text())
        name = "mixerNamedElement"
        entry = policy["labels"][name]
        for locale in policy["supported_locales"]:
            with self.subTest(locale=locale):
                path = root / "observations/evidence" / f"2026-12-12-{locale}-navigation-free.census.jsonl"
                census = proposer._read_census(path)
                rows = census["census"]
                toolbar_path, = {r["path"].rsplit("/", 2)[0] for r in rows
                                 if r["role"] == "AXRadioButton" and "/AXRadioGroup/" in r["path"]
                                 and proposer._records().classify(r, locale) == "mixer.channel_strips"}
                owner_path = toolbar_path.rsplit("/", 1)[0]
                owner, = [r for r in rows if r["path"] == owner_path]
                toolbar, = [r for r in rows if r["path"] == toolbar_path]
                strips, = [r for r in rows if r["role"] == "AXLayoutArea"
                           and r["path"].rsplit("/", 1)[0] == owner_path]
                text = owner["description"]
                self.assertEqual((toolbar["description"], strips["description"]), (text, text))
                samples = [owner, toolbar, strips, dict(owner, title=text, description=None)]
                samples.extend(r for r in rows if r.get("identifier") == "controlBar/mixerButton"
                               or (r["surface"] == "arrange.menus" and r.get("title") == text))
                hits = proposer.proposals_for(dict(census, census=samples), labels)[2][name]
                self.assertCountEqual([(h["surface"], h["role"], h["attribute"]) for h in hits],
                                      [("mixer.channel_strips", r["role"], "description")
                                       for r in (owner, toolbar, strips)])
                if locale in entry["coverage_records"]:
                    self.assertIn(entry["coverage_paths"][locale], owner_path)
                else:
                    self.assertIn(entry["provenance"][text]["path_contains"], owner_path)
                record = entry["coverage_records"].get(locale) or entry["provenance"][text]["record"]
                self.assertEqual(record, f"2026-12-12-{locale}-mixer-channel_strips-census")
                self.assertEqual(entry["coverage_currency"][locale], expected_currency(entry, locale))

    def test_mixer_presentation_uses_radio_and_filter_descriptions(self):
        root = pathlib.Path(guard.REPO) / "docs"
        labels = root / "locale/ui-labels.json"
        policy = json.loads(labels.read_text())
        for locale in policy["supported_locales"]:
            path = root / "observations/evidence" / f"2026-12-12-{locale}-navigation-free.census.jsonl"
            census = proposer._read_census(path)
            rows = [r for r in census["census"] if r["role"] in ("AXRadioButton", "AXCheckBox")
                    and proposer._records().classify(r, locale) == "mixer.channel_strips"
                    and r.get("subrole") == "AXSegment" and r.get("description")]
            original = f"2026-12-12-{locale}-mixer-channel_strips-census"
            filters = original
            if locale not in ("ko-KR", "zh-CN", "zh-TW"):
                self.assertFalse(any(r["role"] == "AXCheckBox" for r in rows))
                filters = f"2026-12-16-{locale}-mixer-filters"
                evidence = json.loads((root / "observations/evidence" / f"{filters}.json").read_text())
                self.assertEqual(evidence["host"]["locale"], locale)
                self.assertTrue(evidence["size_restored"] and evidence["panels_restored"])
                buttons = evidence["census"]
                self.assertEqual(len(buttons), 8)
                self.assertEqual(len({r["description"] for r in buttons}), 8)
                self.assertEqual(len({r["path"].rsplit("/AXCheckBox[", 1)[0] for r in buttons}), 1)
                self.assertTrue(all(r["role"] == "AXCheckBox" and r["subrole"] == "AXSegment"
                                    and r["surface"] == "mixer.channel_strips" for r in buttons))
                rows.extend(buttons)
            samples = list(rows)
            for r in rows:
                samples.extend([dict(r, role="AXMenuItem", surface="arrange.menus"),
                                dict(r, path="AXWindow/AXToolbar"),
                                dict(r, title=r["description"], description=None)])
            hits = proposer.proposals_for(dict(census, census=samples), labels)[2]
            for name, entry in policy["labels"].items():
                if not name.startswith(("mixerPresentation", "mixerTypeFilter")):
                    continue
                with self.subTest(locale=locale, label=name):
                    mode = name.startswith("mixerPresentation")
                    role = "AXRadioButton" if mode else "AXCheckBox"
                    expected = [("mixer.channel_strips", role, "description")]
                    self.assertEqual([(h["surface"], h["role"], h["attribute"])
                                      for h in hits.get(name, [])], expected)
                    records = [v["record"] for v in entry.get("provenance", {}).values()
                               if v["locale"] == locale]
                    if locale in entry.get("coverage_records", {}):
                        records.append(entry["coverage_records"][locale])
                    self.assertEqual(records, [original if mode else filters])
                    self.assertEqual(entry["coverage"][locale], "measured")
                    self.assertEqual(entry["coverage_currency"][locale], expected_currency(entry, locale))

    def test_control_bar_evidence_comes_from_the_mixer_toggle_containers(self):
        root = pathlib.Path(guard.REPO) / "docs"
        labels = root / "locale/ui-labels.json"
        policy = json.loads(labels.read_text())
        for locale in policy["supported_locales"]:
            path = root / "observations/evidence" / f"2026-12-12-{locale}-navigation-free.census.jsonl"
            census = proposer._read_census(path)
            rows = census["census"]
            toggle, = [r for r in rows if r.get("identifier") == "controlBar/mixerButton"]
            toolbar, = [r for r in rows if r["path"] == toggle["path"].rsplit("/", 2)[0]]
            group, = [r for r in rows if r["role"] == "AXGroup" and r["path"].count("/") == 1
                      and any(child["path"].rsplit("/", 1)[0] == r["path"]
                              and child.get("role") == "AXCheckBox"
                              and child.get("description") == toggle["description"] for child in rows)]
            self.assertEqual(toolbar["role"], "AXToolbar")
            self.assertEqual(toolbar["description"] != group["description"], locale == "pt-BR")
            samples = [group, toolbar, dict(group, role="AXMenuItem"),
                       dict(group, description=None, title=group["description"])]
            samples.extend(r for r in rows if r["surface"] == "arrange.menus"
                           and r.get("title") == toolbar["description"])
            hits = proposer.proposals_for(dict(census, census=samples), labels)[2]
            for name in ("controlBarGroupLabel", "transportContainerMetadata"):
                with self.subTest(locale=locale, name=name):
                    expected = [group]
                    if name == "controlBarGroupLabel" or locale != "pt-BR":
                        expected.append(toolbar)
                    self.assertCountEqual(
                        [(h["surface"], h["role"], h["attribute"], h["observed"]) for h in hits[name]],
                        [("arrange.transport", r["role"], "description", r["description"]) for r in expected])
                    entry = policy["labels"][name]
                    records = [v["record"] for v in entry["provenance"].values() if v["locale"] == locale]
                    if locale in entry["coverage_records"]:
                        records.append(entry["coverage_records"][locale])
                    self.assertEqual(records, [f"2026-12-12-{locale}-arrange-transport-census"])
                    self.assertEqual(entry["coverage_currency"][locale], expected_currency(entry, locale))

    def test_mixer_toggle_uses_the_toolbar_checkbox_in_each_locale(self):
        root = pathlib.Path(guard.REPO) / "docs"
        labels = root / "locale/ui-labels.json"
        policy = json.loads(labels.read_text())
        name = "controlBarMixerToggle"
        entry = policy["labels"][name]
        for locale in policy["supported_locales"]:
            with self.subTest(locale=locale):
                path = root / "observations/evidence" / f"2026-12-12-{locale}-navigation-free.census.jsonl"
                census = proposer._read_census(path)
                toggle, = [r for r in census["census"] if r.get("identifier") == "controlBar/mixerButton"]
                text = toggle["description"]
                self.assertEqual(toggle["role"], "AXCheckBox")
                self.assertIn(text, [entry["canonical"], *entry["variants"]])
                rows = [toggle, dict(toggle, role="AXMenuItem"), dict(toggle, path="AXWindow/AXCheckBox"),
                        dict(toggle, description=None, title=text)]
                rows.extend(r for r in census["census"]
                            if r["surface"] == "arrange.menus" and r.get("title") == text)
                hits = proposer.proposals_for(dict(census, census=rows), labels)[2][name]
                self.assertEqual([(h["surface"], h["role"], h["attribute"], h["observed"]) for h in hits],
                                 [("arrange.transport", "AXCheckBox", "description", text)])
                record = entry["coverage_records"].get(locale) or entry["provenance"][text]["record"]
                self.assertEqual(record, f"2026-12-12-{locale}-arrange-transport-census")
                self.assertEqual(entry["coverage_currency"][locale], expected_currency(entry, locale))

    def test_plugin_switcher_requires_its_own_button_description(self):
        root = pathlib.Path(guard.REPO) / "docs"
        labels = root / "locale/ui-labels.json"
        evidence = root / "observations/evidence"
        name = "pluginWindowViewSwitcher"

        def proposals(locale, rows):
            census = {"host": {"locale": locale}, "census": rows}
            return proposer.proposals_for(census, labels)[2]

        for locale in json.loads(labels.read_text())["supported_locales"]:
            with self.subTest(locale=locale):
                path = evidence / f"2026-12-12-{locale}-navigation-free.census.jsonl"
                rows = [json.loads(line) for line in path.read_text().splitlines()]
                hits = proposals(locale, [r for r in rows if r.get("role") == "AXMenuBarItem"])
                self.assertIn("viewMenuBar", hits)
                self.assertEqual(hits.get(name, []), [])

        # Replay the watcher descriptions without treating the old run as a current measurement.
        report = json.loads((evidence / "2026-09-29-904-plug-in-view-switcher-descriptions.json").read_text())
        locales = {"(fr)": "fr-FR", '("pt-BR")': "pt-BR", "(ko)": "ko-KR"}
        for line in report["watcher"]["output_lines"]:
            reading = json.loads(line)
            text = reading["description"]
            button = dict(role="AXMenuButton", path="AXWindow/AXMenuButton",
                          surface="plugin.window", description=text)
            rows = [button, dict(button, role="AXMenuBarItem"), dict(button, surface="arrange.menus"),
                    dict(button, description=None, title=text)]
            with self.subTest(language=reading["lang"]):
                hits = proposals(locales[reading["lang"]], rows).get(name, [])
                self.assertEqual([(h["attribute"], h["observed"]) for h in hits], [("description", text)])

    def test_edit_menu_trim_cannot_measure_track_automation(self):
        root = pathlib.Path(guard.REPO)
        labels = root / "docs/locale/ui-labels.json"
        evidence = root / "docs/observations/evidence/2026-12-12-en-US-navigation-free.census.jsonl"
        rows = [json.loads(line) for line in evidence.read_text().splitlines()]
        menu = next(row for row in rows if row.get("path") ==
                    "AXMenuBar/AXMenuBarItem[Edit]/AXMenu/AXMenuItem[Trim]")
        header = dict(role="AXGroup", surface="arrange.track_headers", description="Automation",
                      path="AXLayoutItem/AXGroup[Automation]", value=menu["title"])
        name = "automationModeTrim"

        def proposed(row):
            census = {"host": rows[0]["host"], "census": [row]}
            return proposer.proposals_for(census, labels)[2].get(name, [])

        for row in (menu, dict(header, role="AXMenuItem"), dict(header, surface="arrange.menus"),
                    dict(header, value=None, help=menu["title"])):
            with self.subTest(row=row):
                self.assertEqual(proposed(row), [])
        self.assertEqual([hit["attribute"] for hit in proposed(header)], ["value"])
        entry = json.loads(labels.read_text())["labels"][name]
        self.assertNotIn("2026-12-12-en-US-arrange-menus-census", entry.get("coverage_records", {}).values())

    def test_mixer_and_setup_roles_qualify_their_own_labels(self):
        root = pathlib.Path(guard.REPO) / "Sources/LogicProMCP/Accessibility"
        for file, role, label in (
            ("AXLogicProElements+Mixer.swift", "kAXSliderRole", "sliderPanHint"),
            ("AXLogicProElements+Mixer.swift", "kAXSliderRole", "sliderVolumeHint"),
            ("ControlSurfaceSetup.swift", "kAXMenuItemRole", "controlSurfaceSetupMenuItem"),
            ("ControlSurfaceSetup.swift", "kAXMenuBarItemRole", "applicationMenuBarItem"),
        ):
            source = (root / file).read_text()
            self.assertEqual(guard.source_problems(source, set()), [])
            for replacement in ("kAXStaticTextRole", "nil"):
                with self.subTest(label=label, replacement=replacement):
                    problems = guard.source_problems(source.replace(role, replacement), set())
                    self.assertTrue(any(label in error for error in problems), problems)

    def test_qualified_application_menu_paths_in_each_language(self):
        root = pathlib.Path(guard.REPO) / "docs"
        policy = json.loads((root / "locale/ui-labels.json").read_text())
        names = {key: {guard.normalized(t).casefold() for t in [row["canonical"], *row["variants"]]}
                 for key, row in policy["labels"].items()}
        paths = [
            ("navigateMenuBar", "goToMenuItem"),
            ("editMenuBar", "moveMenuItem"),
            ("fileMenuBar", "newProjectMenuItem"),
            ("fileMenuBar", "exportMenuItem"),
            ("fileMenuBar", "importMenuItem"),
            ("trackMenuBar", "deleteTrackMenuItem"),
            ("viewMenuBar",),
            ("fileMenuBar", "exportMenuItem", "allMIDITracksAsMIDIFileMenuItem"),
            ("fileMenuBar", "exportMenuItem", "allTracksAsAudioFilesMenuItem"),
            ("fileMenuBar", "importMenuItem", "midiFileMenuItem"),
            ("fileMenuBar", "bounceMenuItem", "projectOrSectionMenuItem"),
            ("fileMenuBar", "saveAsMenuItem"),
            ("navigateMenuBar", "goToMenuItem", "goToPositionMenuItem"),
            ("navigateMenuBar", "createMarkerMenuItem"),
            ("navigateMenuBar", "openMarkerListMenuItem"),
            ("editMenuBar", "tempoMenuItem", "showTempoListMenuItem"),
            ("editMenuBar", "moveMenuItem", "toPlayheadMenuItem"),
            ("windowMenuBar", "hideAllPluginWindowsMenuItem"),
            ("windowMenuBar", "showStepInputKeyboardMenuItem"),
            ("trackMenuBar", "newAudioTrackMenuItem"),
            ("trackMenuBar", "newExternalMIDITrackMenuItem"),
            ("trackMenuBar", "newSessionPlayerTrackMenuItem"),
            ("trackMenuBar", "newSoftwareInstrumentTrackMenuItem"),
            ("trackMenuBar", "renameTrackMenuItem"),
            ("trackMenuBar", "toggleHideViewMenuItem"),
        ]
        for command in ("controlSurfaceSetupMenuItem", "controlSurfaceSettingsMenuItem"):
            paths.append(("applicationMenuBarItem", "controlSurfacesMenuItem", command))
        for leaf in ("AudioChannel", "CreationDate", "InstrumentName", "MIDIChannel", "OutputChannel",
                     "TrackName", "Used"):
            paths.append(("trackMenuBar", "sortTracksByMenuItem", f"sortTracksBy{leaf}MenuItem"))
        for locale in policy["supported_locales"]:
            evidence = root / "observations/evidence" / f"2026-12-12-{locale}-navigation-free.census.jsonl"
            rows = [json.loads(line) for line in evidence.read_text().splitlines()]
            self.assertEqual(rows[0]["host"]["locale"], locale)
            menus = [r for r in rows if r.get("surface") == "arrange.menus"]
            for path in paths:
                with self.subTest(locale=locale, path=path):
                    parent = "AXMenuBar"
                    for index, key in enumerate(path):
                        role = "AXMenuItem" if index else "AXMenuBarItem"
                        hits = [r for r in menus if r["role"] == role
                                and guard.normalized(r.get("title", "")).casefold() in names[key]
                                and r["path"] == f"{parent}/{role}[{r['title']}]"]
                        # Keep both siblings for window verification where the titles coincide.
                        # The historic Simplified Chinese Setup title also matches Settings.
                        if key in ("controlSurfaceSetupMenuItem", "controlSurfaceSettingsMenuItem"):
                            shared = locale in ("ko-KR", "ja-JP", "zh-TW")
                            legacy = locale == "zh-CN" and key == "controlSurfaceSetupMenuItem"
                            self.assertEqual(len(hits), 2 if shared or legacy else 1, key)
                            break
                        self.assertEqual(len(hits), 1, key)
                        if key in ("sortTracksByInstrumentNameMenuItem", "sortTracksByMIDIChannelMenuItem",
                                   "newProjectMenuItem"):
                            self.assertEqual(policy["labels"][key]["coverage_currency"][locale],
                                             expected_currency(policy["labels"][key], locale))
                        parent = hits[0]["path"] + "/AXMenu"

    def test_save_commit_titles_match_each_recorded_panel(self):
        root = pathlib.Path(guard.REPO) / "docs"
        policy = json.loads((root / "locale/ui-labels.json").read_text())
        label = policy["labels"]["saveConfirmationButton"]
        self.assertEqual(label["match"], "exact")
        titles = {label["canonical"], *label["variants"]}
        for locale in policy["supported_locales"]:
            with self.subTest(locale=locale):
                evidence = root / "observations/evidence" / f"2026-12-12-{locale}-navigation.census.jsonl"
                rows = [json.loads(line) for line in evidence.read_text().splitlines()]
                self.assertEqual(rows[0]["host"]["locale"], locale)
                panel, = [r for r in rows if r.get("identifier") == "save-panel"
                          and r["surface"] == "project.lifecycle" and r["role"] == "AXWindow"]
                buttons = [r for r in rows if r.get("role") == "AXButton"
                           and r["path"].startswith(panel["path"] + "/")]
                commit, = [r for r in buttons if r.get("identifier") == "OKButton"]
                self.assertEqual([b for b in buttons if b.get("title") in titles], [commit])
                self.assertEqual(label["coverage"][locale], "measured")

    def test_arrange_content_resolves_without_generic_fallback(self):
        root = pathlib.Path(guard.REPO) / "docs"
        policy = json.loads((root / "locale/ui-labels.json").read_text())
        explicit = policy["labels"]["trackContentExplicit"]
        descriptions = {s.casefold() for s in [explicit["canonical"], *explicit["variants"]]}
        for locale in policy["supported_locales"]:
            with self.subTest(locale=locale):
                evidence = root / "observations/evidence" / f"2026-12-12-{locale}-navigation-free.census.jsonl"
                rows = [json.loads(line) for line in evidence.read_text().splitlines()]
                self.assertEqual(rows[0]["host"]["locale"], locale)
                matches = [r for r in rows if r.get("role") == "AXGroup"
                           and r["surface"] == "arrange.window"
                           and r.get("description", "").casefold() in descriptions]
                self.assertEqual(len(matches), 1)
                self.assertIn("/AXScrollArea/AXGroup[", matches[0]["path"])

    def test_swift_multiline_and_block_comments(self):
        for source in (
            'let value = """\n  Mute\n  """',
            'let value = #"""\n  設定\n  """#',
            '/* note */ let value = "Mute"',
            'let title =\n  "pan"',
            'AXLocalePolicy.moveMenuItem /* reason */ .matches(title)',
            'menuItem(under: /* unknown */ nil, matching: AXLocalePolicy.moveMenuItem)',
            'menuItem(under: (nil), matching: AXLocalePolicy.moveMenuItem)',
        ):
            with self.subTest(source=source):
                self.assertTrue(guard.source_problems(source, {"Mute", "pan"}))
        self.assertEqual(guard.source_problems('/*\n "Mute"\n */', {"Mute"}), [])

    def test_string_boundaries_preserve_following_code(self):
        for literal in (
            '/["]/',
            r'#"\"#', r'##"\"##', '"""\npart \\\nmore\n"""',
            '#"""\npart \\#\nmore\n"""#',
        ):
            with self.subTest(literal=literal):
                prefix = 'let text = ' + literal + '\n'
                source = (prefix + 'findMenuItem(matching: AXLocalePolicy.moveMenuItem)\n'
                          + 'let title = "Mute"')
                failures = guard.source_problems(source, {"Mute"})
                self.assertCountEqual([int(item.split(':')[0]) for item in failures],
                                      [prefix.count('\n') + 1, prefix.count('\n') + 2])

    def test_escapes_use_the_swift_string_delimiter(self):
        for literal in (r'#"\#u{C124}"#', r'##"\##u{C124}"##', '"""\nMu\\\nte\n"""'):
            with self.subTest(literal=literal):
                self.assertTrue(guard.source_problems('let title = ' + literal, {"Mute"}))
        for literal in (r'#"\u{C124}"#', r'##"\#u{C124}"##', r'"\\u{C124}"'):
            with self.subTest(literal=literal):
                self.assertEqual(guard.source_problems('let text = ' + literal, set()), [])

    def test_interpolation_contains_executable_swift(self):
        for expression in (
            r'"\(findMenuItem(matching: AXLocalePolicy.moveMenuItem))"',
            r'#"item \#(findButton(title: "Mute"))"#',
            r'"\(name ?? "設定")"',
            r'"\(format("text \(findButton(title: "pan"))"))"',
            r'"\(format(")", /* ) */ findButton(title: "Mute")))"',
        ):
            with self.subTest(expression=expression):
                problems = guard.source_problems('\nlet s = ' + expression, {"Mute", "pan"})
                self.assertEqual([p.split(":")[0] for p in problems], ["2"])
        for expression in (
            r'#"example \(findButton(title: "Mute"))"#',
            r'"\\(findMenuItem(matching: AXLocalePolicy.moveMenuItem))"',
            r'"\(findMenuItem(under: parent, matching: AXLocalePolicy.moveMenuItem))"',
            r'/* outer /* inner */ "Mute" */',
        ):
            self.assertEqual(guard.source_problems(expression, {"Mute"}), [])

    def test_protocol_snapshot_is_one_string(self):
        listing = 'let listingJSON = #"""\n{"name": "Mixer"}\n"""#\n'
        self.assertEqual(guard.source_problems(listing, {"Mixer"}), [])
        self.assertEqual(len(guard.source_problems(listing + 'let title = "Mixer"', {"Mixer"})), 1)

    def test_literal_bypasses(self):
        for text in ('"Mute"', '"設定"', '"Édition"', '"some\u00a0label"', '"\\u{C124}정"'):
            with self.subTest(text=text):
                self.assertTrue(guard.source_problems('let text = ' + text, {"Mute"}))

    def test_short_and_lowercase_titles_are_checked_at_ui_lookups(self):
        for source in ('findButton(title: "OK")', 'if menuTitle == "pan" {', 'let title = "read"'):
            with self.subTest(source=source):
                self.assertTrue(guard.source_problems(source, {"OK", "pan", "read"}))
        self.assertEqual(guard.source_problems('params["pan"]', {"pan"}), [])

    def test_scoped_lookups_and_comments(self):
        source = '''// "Mute"
            let url = "https://example.invalid/"
            menuItem(AXLocalePolicy.importMenuItem, under: "menu bar item fileName of menu bar 1")
            menuItem(labelPath: [AXLocalePolicy.navigateMenuBar, AXLocalePolicy.goToMenuItem])
            findDescendant(of: group, role: kAXMenuItemRole, matching: AXLocalePolicy.moveMenuItem)
        '''
        self.assertEqual(guard.source_problems(source, {"Mute"}), [])

    def test_normalized_labels_and_escaped_characters(self):
        for literal in ('" Mute "', '"Cafe\\u{301}"', '"\\u{110000}"'):
            with self.subTest(literal=literal):
                self.assertTrue(guard.source_problems('let text = ' + literal, {"Mute", "Café"}))

    def test_only_the_lookup_own_arguments_can_qualify_it(self):
        for call in (
            'findDescendant(of: root(), matching: AXLocalePolicy.moveMenuItem)',
            'findMenuItem(of: node(role: .button), matching: AXLocalePolicy.goToMenuItem)',
            'menuItem(under: nil, matching: AXLocalePolicy.moveMenuItem)',
            'findMenuItem(note: "role: button", matching: AXLocalePolicy.moveMenuItem)',
            'AXLocalePolicy.goToMenuItem.containsNormalized(title)',
        ):
            with self.subTest(call=call):
                self.assertTrue(guard.source_problems(call, set()))
        scoped = 'findMenuItem(of: root(), role: roleFor(item), matching: AXLocalePolicy.moveMenuItem)'
        self.assertEqual(guard.source_problems(scoped, set()), [])

    def test_lookup_scope_must_be_nonempty_and_belong_to_the_call(self):
        for call in (
            'findMenuItem(role: "", matching: AXLocalePolicy.goToMenuItem)',
            'findMenuItem(role: .none, matching: AXLocalePolicy.moveMenuItem)',
            'findMenuItem(inMenuBar: false, matching: AXLocalePolicy.moveMenuItem)',
            'findDescendant(of: root, matching: wrap(AXLocalePolicy.moveMenuItem))',
            'findDescendant(of: root, matching: AXLocalePolicy.controlSurfaceNewMenuButton)',
            'findMenuItem(of: root, matching: AXLocalePolicy.markerListEditMenuButton)',
            'menuItem(labelPath: [nil, AXLocalePolicy.goToMenuItem].compactMap { $0 })',
            'menuItem(labelPath: [AXLocalePolicy.goToMenuItem, nil].compactMap { $0 })',
        ):
            with self.subTest(call=call):
                self.assertTrue(guard.source_problems(call, set()))

    def test_direct_menu_title_searches_with_swift_closures(self):
        for expression in (
            'AXLocalePolicy.moveMenuItem.labels.contains { $0 == title }',
            'AXLocalePolicy.goToMenuItem.labels.first(where: { $0 == title })',
            'AXLocalePolicy.moveMenuItem.labels.firstIndex(of: title)',
            'AXLocalePolicy.goToMenuItem.labels.last { $0 == title }',
            'AXLocalePolicy.goToMenuItem.labels.lastIndex(where: { $0 == title })',
            'AXLocalePolicy.controlSurfaceSetupMenuItem.labels.filter { title == $0 }',
        ):
            with self.subTest(expression=expression):
                self.assertTrue(guard.source_problems(expression, set()))
        for expression in (
            'let titles = AXLocalePolicy.moveMenuItem.labels',
            'let first = AXLocalePolicy.moveMenuItem.labels.first',
            'findMenuItem(under: parent, matching: AXLocalePolicy.goToMenuItem.labels)',
        ):
            self.assertEqual(guard.source_problems(expression, set()), [])

    def test_empty_scope_and_transformed_paths_do_not_prove_a_parent(self):
        for call in (
            'findMenuItem(under: Optional.none, matching: AXLocalePolicy.goToMenuItem)',
            'findMenuItem(role: Optional<String>.none, matching: AXLocalePolicy.moveMenuItem)',
            'menuItem(parentPath: ["  "], matching: AXLocalePolicy.moveMenuItem)',
            'menuItem(parentPath: [parent, ""], matching: AXLocalePolicy.moveMenuItem)',
            'menuItem(parentPath: [parent].filter { _ in false }, matching: AXLocalePolicy.moveMenuItem)',
            'menuItem(labelPath: [AXLocalePolicy.navigateMenuBar, AXLocalePolicy.goToMenuItem].filter { $0.matches(title) })',
            'menuItem(labelPath: [AXLocalePolicy.navigateMenuBar, AXLocalePolicy.goToMenuItem].compactMap { $0.matches(title) ? $0 : nil })',
        ):
            with self.subTest(call=call):
                self.assertTrue(guard.source_problems(call, set()))
        for call in (
            'menuItem(labelPath: [parent, AXLocalePolicy.moveMenuItem, ], runtime: runtime)',
            'menuItem(parentPath: ["File"], matching: AXLocalePolicy.moveMenuItem)',
        ):
            self.assertEqual(guard.source_problems(call, set()), [])

    def test_scope_must_be_a_complete_top_level_argument(self):
        for argument in (
            'under: enabled ? parent : nil',
            'inMenuBar: enabled && false',
            'role: String()',
            'role: Optional(nil)',
            'role: .some("")',
            'metadata: [key: name, role: button, other: text]',
            'metadata: [key: name, parentPath: [parent], other: text]',
            'metadata: [key: name, labelPath: [parent, item], other: text]',
            r'under: "\t\n"',
            r'parentPath: ["\r"]',
            r'under: #"\#t"#',
        ):
            with self.subTest(argument=argument):
                call = f'findMenuItem({argument}, matching: AXLocalePolicy.goToMenuItem)'
                self.assertTrue(guard.source_problems(call, set()))
        for argument in (
            'role: .menuItem', 'under: owner.menu', 'inMenuBar: true', 'under: 메뉴',
            'role: roleFor(item, fallback: .menuItem)',
            'parentPath: [owner, submenu]', r'under: #"\t"#',
        ):
            with self.subTest(argument=argument):
                call = f'findMenuItem({argument}, matching: AXLocalePolicy.goToMenuItem)'
                self.assertEqual(guard.source_problems(call, set()), [])

    def test_menu_lookups_beyond_the_korean_inventory(self):
        for key in (
            "bounceMenuItem", "eventPositionAsTimeMenuItem", "importMenuItem",
            "markerListDeleteMenuItem", "controlSurfaceInstallMenuItem", "tempoMenuItem",
            "createMarkerMenuItem", "editMenuBar", "markerListEditMenuButton",
            "controlSurfaceNewMenuButton", "newProjectMenuItem", "exportMenuItem",
            "sortTracksByAudioChannelMenuItem",
        ):
            with self.subTest(key=key):
                direct = f'AXLocalePolicy.{key}.labels.contains(title)'
                self.assertTrue(guard.source_problems(direct, set()))
                scoped = f'findMenuItem(role: kAXMenuItemRole, matching: AXLocalePolicy.{key})'
                self.assertEqual(guard.source_problems(scoped, set()), [])
        for key in ("applicationMenuBarItem", "pluginMenuUtility", "pluginMenuAudioUnits",
                    "pluginMenuAudioUnitsManufacturerItem", "mixerMenuShowDirection",
                    "mixerMenuHideDirection", "undoMenuItemPrefix"):
            with self.subTest(key=key):
                call = f'findMenuItem(matching: AXLocalePolicy.{key})'
                self.assertTrue(guard.source_problems(call, set()))
        for key in ("bounceMenuItem", "markerListDeleteMenuItem", "editMenuBar",
                    "controlSurfaceNewMenuButton", "markerListEditMenuButton", "exportMenuItem"):
            with self.subTest(key=key):
                self.assertTrue(guard.source_problems(f'AXLocalePolicy.{key}.matches(title)', set()))

    def test_removing_each_menu_role_filter_exposes_the_title_lookup(self):
        root = pathlib.Path(guard.REPO) / "Sources/LogicProMCP"
        for path, role, label in (
            ("Accessibility/ControlSurfaceSetup.swift", '"AXMenuButton"', "controlSurfaceNewMenuButton"),
            ("Channels/AccessibilityChannel+MarkerNaming.swift", "kAXCheckBoxRole", "markerListEditMenuButton"),
        ):
            with self.subTest(path=path):
                source = (root / path).read_text()
                self.assertEqual(guard.source_problems(source, set()), [])
                mutant = source.replace(role, '"AXStaticText"')
                problems = guard.source_problems(mutant, set())
                self.assertTrue(any(label in error for error in problems), problems)

    def test_view_switcher_requires_the_button_census_for_its_description(self):
        path = pathlib.Path(guard.REPO) / "Sources/LogicProMCP/HostParameters/ControlsViewBooleanParameterWriter.swift"
        source = path.read_text()
        self.assertEqual(guard.source_problems(source, set()), [])
        for old, new in (
            ("role: kAXMenuButtonRole", "role: kAXStaticTextRole"),
            ("for menuButton in menuButtons", "for menuButton in children"),
            ("descriptionResult(of: menuButton,", "descriptionResult(of: window,"),
            ("pluginWindowViewSwitcher.matches(description,", "pluginWindowViewSwitcher.matches(title,"),
        ):
            with self.subTest(old=old):
                failures = guard.source_problems(source.replace(old, new), set())
                self.assertTrue(any("pluginWindowViewSwitcher" in error for error in failures), failures)
        for call in ("findDescendant(matching: AXLocalePolicy.pluginWindowViewSwitcher)",
                     "AXLocalePolicy.pluginWindowViewSwitcher.labels.contains(title)"):
            with self.subTest(call=call):
                self.assertTrue(guard.source_problems(call, set()))

    def test_event_list_element_matches_requires_the_filtered_role(self):
        path = pathlib.Path(guard.REPO) / "Sources/LogicProMCP/MIDIReadback/EventListReadbackCollector.swift"
        source = path.read_text()
        self.assertEqual(guard.source_problems(source, set()), [])
        for role in ("kAXMenuButtonRole", "kAXMenuItemRole"):
            with self.subTest(role=role):
                mutant = source.replace("role: " + role + " as String,", "")
                self.assertTrue(guard.source_problems(mutant, set()))
        self.assertTrue(guard.source_problems(
            "AXLocalePolicy.elementMatches(row, AXLocalePolicy.viewMenuBar, runtime: runtime)", set()))
        self.assertTrue(guard.source_problems(
            "AXLocalePolicy.elementMatchesResult(item, AXLocalePolicy.eventPositionAsTimeMenuItem, runtime: runtime)",
            set()))
        self.assertIn("elementMatchesResult(", source)
        self.assertTrue(guard.source_problems(
            "let item = uniqueMenuTarget(census.matches, labels: AXLocalePolicy.showMixerMenuItem)\n"
            "_ = AXLocalePolicy.elementMatchesResult(item, AXLocalePolicy.mixerMenuShowDirection, runtime: runtime)",
            set()))
        self.assertEqual(guard.source_problems(
            "let item = uniqueMenuTarget(census.matches, role: kAXMenuItemRole as String, labels: AXLocalePolicy.showMixerMenuItem)\n"
            "_ = AXLocalePolicy.elementMatchesResult(item, AXLocalePolicy.mixerMenuShowDirection, runtime: runtime)",
            set()), [])

    def test_unscoped_menu_lookups(self):
        for source in (
            'rows.first { AXLocalePolicy.moveMenuItem.hasPrefixAny($0.title) }',
            'menuItem(labelPath: [AXLocalePolicy.goToMenuItem])',
            'let found = AXLocalePolicy.moveMenuItem.matches(title)',
            'let found = AXLocalePolicy.moveMenuItem.containsAny(in: title)',
            'menuItemRead(labelPath: [AXLocalePolicy.goToMenuItem].compactMap { $0 })',
            'menuItemRead(labelPath: labels + [AXLocalePolicy.moveMenuItem])',
            'menuItemRead(labelPath: [AXLocalePolicy . moveMenuItem])',
            'AXLocalePolicy.moveMenuItem.labels.contains(title)',
            'let found = AXLocalePolicy.controlSurfaceSetupMenuItem.matches(title)',
            'findDescendant(of: group, matching: AXLocalePolicy.moveMenuItem)',
        ):
            with self.subTest(source=source):
                self.assertTrue(guard.source_problems(source, set()))


if __name__ == "__main__":
    unittest.main()
