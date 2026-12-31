#!/usr/bin/env python3
"""The decisions of one English run, each with the text Logic shows in its place in nine other languages.

    LPM_LANGUAGE_TRACE=<trace.jsonl> LogicProMCP ...      a debug build, one run in English
    python3 Scripts/language_pairs.py <trace.jsonl> <pairs.json>          needs Logic, does not start it
    LPM_LANGUAGE_PAIRS=<pairs.json> swift test --filter LanguageLockstepTests

The test asks the product's own code each question again with the text of every language. The trace is written
by `LanguageTrace`. The pairs hold Apple's texts and stay out of the repository.

Where a text of language X comes from, in this order:
  measured  the ten censuses in docs/observations/evidence, joined by position, and `--measured` files
            ({"text": English, "attribute", "role", "locale", "shown", "logic"} per line)
  row       every row of Logic's tables with this English value; several rows are several alternatives
  pattern   a row such as `%ld Events`; what stands in its place is looked up again
  parts     a text the product joined from several texts it read, or Logic from several rows
The test names the rows of the command table that must run live in a language: every row with a call that made a
decision which did not come out PROVED, that compared two texts of Logic with each other (LB-246), or that read a
text which reached no decision the trace knows.

An alternative is a list of spellings that must ALL be understood: numbers with a comma come beside those with
a point, because the decimal mark follows the region and not the language (#1939).
"""
import argparse
import collections
import difflib
import glob
import importlib.util
import itertools
import json
import os
import pickle
import re
import sys
import unicodedata

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "Scripts"))
import logic_canon as canon  # noqa: E402

LOCALES = {"de-DE": "de", "es-ES": "es", "fr-FR": "fr", "it-IT": "it", "ja-JP": "ja", "ko-KR": "ko",
           "pt-BR": "pt", "zh-CN": "zh_CN", "zh-TW": "zh_TW"}
DECIMAL_COMMA = {"de-DE", "es-ES", "fr-FR", "it-IT", "pt-BR"}
CENSUS_ATTRIBUTES = {"title": "AXTitle", "description": "AXDescription", "help": "AXHelp", "value": "AXValue"}
SPECIFIER = re.compile(r"%(?:\d+\$)?[-+ 0#]*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z)?[@dDuUxXoOfeEgGcCsSaA]")
#: More alternatives than this say nothing about the place any more.
LIMIT = 24


def fold(text):
    """As the product compares: NFC, no-break space as a space, no format characters, no case."""
    text = unicodedata.normalize("NFC", text).replace(" ", " ").replace(" ", " ")
    return "".join(c for c in text if unicodedata.category(c) != "Cf").strip().casefold()


def has_words(text):
    return any(c.isalpha() for c in text)


def corpus(app, cache):
    if cache and os.path.exists(cache):
        with open(cache, "rb") as handle:
            return pickle.load(handle)
    rows = collections.defaultdict(dict)
    for source, extract in (("quickhelp", canon.extract_quickhelp), ("strings", canon.extract_strings),
                            ("strings", canon.extract_nibstrings), ("niblabels", canon.extract_niblabels),
                            ("stringsdict", canon.extract_stringsdict)):
        for unit, locale, key, field, value in extract(app):
            if field != "Anchor":
                rows[(source, unit, key, field)].setdefault(locale, value)
    rows = dict(rows)
    if cache:
        with open(cache, "wb") as handle:
            pickle.dump(rows, handle)
    return rows


class Tables:
    def __init__(self, rows, measured, without_quick_help):
        self.rows, self.measured, self.without_quick_help = rows, measured, without_quick_help
        self.index, self.patterns = collections.defaultdict(list), []
        for key, values in rows.items():
            english = values.get("en") or values.get("-")
            if not english or not english.strip():
                continue
            self.index[fold(english)].append(key)
            spots = list(SPECIFIER.finditer(english))
            if not spots or len(spots) > 4 or "%#@" in english:
                continue
            fixed = [english[a:b] for a, b in zip([0] + [m.end() for m in spots], [m.start() for m in spots] + [len(english)])]
            if sum(c.isalnum() for c in "".join(fixed)) < 2:
                continue
            pattern = re.escape(self._keep(fixed[0]))
            for spot, piece in zip(spots, fixed[1:]):
                pattern += ("(.+?)" if spot.group()[-1] in "@sS" else r"([-+0-9.,]+)") + re.escape(self._keep(piece))
            longest = max((self._keep(p) for p in fixed), key=len)
            self.patterns.append((longest, re.compile(pattern, re.S), key))
        self.known = {}

    @staticmethod
    def _keep(piece):
        return fold("|" + piece + "|")[1:-1]

    def shown(self, key, locale):
        """What Foundation answers for this row: a missing translation falls back to English."""
        values = self.rows[key]
        if key[0] == "quickhelp" and LOCALES[locale] in self.without_quick_help:
            return ""   # Italian, Portuguese and Traditional Chinese Logic ships no Quick Help and publishes none (#1697)
        value = values.get(LOCALES[locale])
        if value is None and key[0] == "stringsdict" and key[3] == "one":
            value = self.rows.get(key[:3] + ("other",), {}).get(LOCALES[locale])
        return value or values.get("en") or values.get("-")

    def find(self, text, locale, attribute="", role="", depth=0):
        """(how, [alternative]) with an alternative = [spelling that must be understood, ...]."""
        question = (text, locale, attribute, role)
        if question not in self.known:
            how, found = self._find(text, locale, attribute, role, depth)
            unique = []
            for spellings in found:
                if spellings not in unique:
                    unique.append(spellings)
            self.known[question] = (how, unique) if len(unique) <= LIMIT else ("too many", [])
        return self.known[question]

    def _find(self, text, locale, attribute, role, depth):
        # Read at such a place, a reading decides. For a text without a place it is one alternative more.
        seen = self.measured.get((fold(text), locale), set())
        here = sorted({t for t, a, r in seen if (not attribute or a == attribute) and (not role or r == role)})
        if here and attribute and role:
            return "measured", [[t] for t in here]
        how, found = self._look_up(text, locale, attribute, depth)
        return ("measured" if here and not found else how), [[t] for t in here] + found

    def _look_up(self, text, locale, attribute, depth):
        if not has_words(text):
            return "no words", [self._number(text, locale)]
        keys = self.index.get(fold(text), [])
        if attribute != "AXHelp":
            keys = [k for k in keys if k[0] != "quickhelp"] or keys
        if keys:
            found = [[self.shown(k, locale)] for k in keys]
            # `1 bar` is a row of its own (Korean `한 마디`) and an instance of `%@ bar` (`1 마디`).
            if any(c.isdigit() for c in text) and depth <= 2:
                found += self._pattern(text, locale, attribute, depth)[1]
            return "row", found
        if depth > 2:
            return "none", []
        for finder in (self._pattern, self._prefixed_help):
            how, found = finder(text, locale, attribute, depth)
            if found:
                return how, found
        return "none", []

    @staticmethod
    def _number(text, locale):
        comma = re.sub(r"(?<=\d)\.(?=\d+(?:\D|$))", ",", text) if text.count(".") == 1 else text
        return [text, comma] if locale in DECIMAL_COMMA and comma != text else [text]

    def _pattern(self, text, locale, attribute, depth):
        folded, best = fold(text), []
        for longest, pattern, key in self.patterns:
            if longest in folded:
                match = pattern.fullmatch(folded)
                if match:
                    best.append((len(folded) - sum(map(len, match.groups())), match.groups(), key))
        if not best:
            return "none", []
        fixed = max(b[0] for b in best)
        out = []
        for size, _groups, key in best:
            if size != fixed:
                continue
            groups = [text[slice(*span)] for span in self._spans(key, text)]
            if not groups:
                continue
            # What fills the place is text of its own ("1 bar") or a name, which stays as it is.
            fills = [(self.find(g, locale, "", "", depth + 1)[1][:4] or [[g]]) for g in groups]
            for choice in itertools.islice(itertools.product(*fills), 8):
                spellings = [[c[0] for c in choice]] + ([[c[-1] for c in choice]] if any(len(c) > 1 for c in choice) else [])
                out.append([self._fill(self.shown(key, locale), s) for s in spellings])
        return "pattern", out

    def _spans(self, key, text):
        english = self.rows[key].get("en") or self.rows[key].get("-")
        plain = unicodedata.normalize("NFC", text)
        pattern, last = "", 0
        for spot in SPECIFIER.finditer(english):
            pattern += re.escape(english[last:spot.start()]).replace(" ", r"\s")
            pattern += "(.+?)" if spot.group()[-1] in "@sS" else r"([-+0-9.,]+)"
            last = spot.end()
        pattern += re.escape(english[last:]).replace(" ", r"\s")
        match = re.fullmatch(r"\s*" + pattern + r"\s*", plain, re.S | re.I)
        return [match.span(i + 1) for i in range(match.re.groups)] if match else []

    @staticmethod
    def _fill(template, groups):
        order = iter(groups)

        def put(match):
            place = re.match(r"%(\d+)\$", match.group())
            if place and int(place.group(1)) <= len(groups):
                return groups[int(place.group(1)) - 1]
            return next(order, "")
        return SPECIFIER.sub(put, template).replace("%%", "%")

    def _prefixed_help(self, text, locale, attribute, depth):
        """`Play   ⌅, Play button. …`: Logic puts the shortcut's name before the help of the control."""
        if attribute != "AXHelp":
            return "none", []
        for match in re.finditer(r"[,.] +|   +", text):
            keys = self.index.get(fold(text[match.end():]))
            if keys:
                return "row behind a prefix", [[self.shown(k, locale)] for k in keys]
        return "none", []


def census_pairs(repo):
    """{(folded English, locale): {(shown, attribute, role)}} from the censuses of all ten languages."""
    pairs = collections.defaultdict(set)

    def load(locale, kind):
        path = glob.glob(os.path.join(repo, "docs/observations/evidence", f"2026-12-12-{locale}-{kind}.census.jsonl"))
        if not path:
            return []
        with open(path[0], encoding="utf-8") as handle:
            return [row for row in map(json.loads, handle) if "path" in row]

    def shape(row):
        return row["surface"], row["role"], row.get("subrole"), row.get("identifier")

    for kind in ("navigation-free", "navigation"):
        english = load("en-US", kind)
        for locale in LOCALES:
            other = load(locale, kind)
            blocks = difflib.SequenceMatcher(None, [shape(r) for r in english], [shape(r) for r in other],
                                             autojunk=False).get_matching_blocks()
            for start, there, size in blocks:
                for offset in range(size):
                    a, b = english[start + offset], other[there + offset]
                    for name, attribute in CENSUS_ATTRIBUTES.items():
                        if (isinstance(a.get(name), str) and isinstance(b.get(name), str) and has_words(a[name])
                                and (b[name] or name == "help")):
                            pairs[(fold(a[name]), locale)].add((b[name], attribute, a["role"]))
    return pairs


def plausible(pairs, rows_index):
    """A pair is believed when the tables know it too or when it is the only answer for its English text.

    The censuses are joined by position. Where one language has an element more, a block can slip by one.
    """
    kept = {}
    for (text, locale), shown in pairs.items():
        table = rows_index(text, locale)
        good = {s for s in shown if fold(s[0]) in table}
        kept[(text, locale)] = good or (shown if len({fold(s[0]) for s in shown}) == 1 else set())
    return kept


def declared_sets(policy):
    """[(name, canonical, variants)] of every LabelSet in the policy, read by the guard's own reader."""
    spec = importlib.util.spec_from_file_location("labelsets", os.path.join(REPO, "Scripts", "check-labelsets-are-derived.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with open(policy, encoding="utf-8") as handle:
        return [(name, members[0], members[1:]) for name, members, _row in module.declarations(handle.read()) if members]


def current(sets, canonical, variants):
    """The set as the sources declare it now: a repaired label needs no new English run."""
    same = [s for s in sets if s[1] == canonical]
    if not same:
        return "", canonical, variants
    return max(same, key=lambda s: len(set(s[2]) & set(variants)) - len(set(variants) - set(s[2])))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("trace")
    parser.add_argument("pairs")
    parser.add_argument("--app", default=canon.DEFAULT_APP)
    parser.add_argument("--measured", action="append", default=[], help="pairs read from Logic for what the tables leave open")
    parser.add_argument("--policy", default=os.path.join(REPO, "Sources/LogicProMCP/Accessibility/AXLocalePolicy.swift"))
    parser.add_argument("--cache", help="keep Logic's tables here between two calls (reading them takes 40 seconds)")
    args = parser.parse_args(argv)

    lines = []
    with open(args.trace, encoding="utf-8") as handle:
        for line in handle:
            try:
                lines.append(json.loads(line))
            except ValueError:
                print(f"unreadable line: {line[:80]!r}", file=sys.stderr)

    rows = corpus(args.app, args.cache)
    tables = Tables(rows, {}, canon.quickhelp_resource_fallbacks(args.app))
    measured = plausible(census_pairs(REPO), lambda text, locale: {fold(tables.shown(k, locale)) for k in tables.index.get(text, [])})
    measured = collections.defaultdict(set, measured)
    for path in args.measured:
        with open(path, encoding="utf-8") as handle:
            read = [json.loads(line) for line in handle if line.strip()]
        for pair in read:   # a reading made for this purpose replaces what the census says of the same place
            key = (fold(pair["text"]), pair["locale"])
            measured[key] = {s for s in measured[key] if (s[1], s[2]) != (pair.get("attribute"), pair.get("role"))}
        for pair in read:
            measured[(fold(pair["text"]), pair["locale"])].add((pair["shown"], pair.get("attribute", ""), pair.get("role", "")))
    tables.measured = measured

    places = collections.defaultdict(set)   # (operation, folded text) -> where it was read
    reads = collections.defaultdict(dict)
    for line in lines:
        if line["kind"] == "read":
            places[(line["operation"], fold(line["text"]))].add((line["attribute"], line["role"]))
            reads[line["operation"]].setdefault(fold(line["text"]), line["text"])

    def joined(text, operation, locale):
        """A text the product put together from texts it had read, with their separators kept."""
        rest, parts = text, []
        known = sorted((t for t in reads[operation] if len(t) > 1), key=len, reverse=True)
        while rest:
            head = next((t for t in known if fold(rest).startswith(t) and rest[:len(t)].casefold() == t), None)
            if head:
                parts.append((rest[:len(head)], True))
                rest = rest[len(head):]
            elif rest[0].isalnum():
                return []
            else:
                parts.append((rest[0], False))
                rest = rest[1:]
        if sum(p[1] for p in parts) < 2:
            return []
        choices = []
        for part, was_read in parts:
            choices.append(([a[0] for a in tables.find(part, locale)[1]][:4] or [part]) if was_read else [part])
        lower = text == text.lower()
        return [[("".join(c)).lower() if lower else "".join(c)] for c in itertools.islice(itertools.product(*choices), LIMIT)]

    sets = declared_sets(args.policy)
    asked = {}
    calls, compared, row = collections.defaultdict(set), collections.defaultdict(set), "-"
    for line in lines:
        if line["kind"] == "row":
            row = line["row"]
        elif line["kind"] == "call":
            calls[row].add(line["operation"])
        elif line["kind"] == "compared":
            compared[line["operation"]].add(line["place"])
        if line["kind"] not in ("labels", "parse"):
            continue
        if line["kind"] == "labels":
            name, canonical, variants = current(sets, line["canonical"], line["variants"])
            key = ("labels", canonical, tuple(variants), line["mode"], line["text"])
        else:
            name, canonical, variants = line["function"], "", []
            key = ("parse", name, line["text"])
        entry = asked.setdefault(key, {"kind": line["kind"], "name": name, "canonical": canonical, "variants": variants,
                                       "mode": line.get("mode", ""), "text": line["text"], "operations": set(), "shown": {}})
        entry["operations"].add(line["operation"])

    counts = collections.Counter()
    for entry in asked.values():
        text = entry["text"]
        where = set().union(*(places[(op, fold(text))] for op in entry["operations"])) or {("", "")}
        for locale in LOCALES:
            how, found = "none", []
            if entry["name"] == "quantizeItem":
                # The tables do not say whether Logic translates an identifier with its title (LB-246): both are asked.
                identifier, title = text.split("\n", 1)
                how, titles = tables.find(title, locale, "AXTitle", "AXMenuItem")
                found = [[i + "\n" + t[0]] for t in titles for i in dict.fromkeys((identifier, t[0]))]
            for attribute, role in sorted(where) if not found else []:
                how, more = tables.find(text, locale, attribute, role)
                found += [m for m in more if m not in found]
            if not found:
                for operation in sorted(entry["operations"]):
                    found = joined(text, operation, locale)
                    if found:
                        how = "parts"
                        break
            entry["shown"][locale] = {"how": how, "alternatives": found}
            counts[how] += 1
        entry["read"] = where != {("", "")}
        entry["operations"] = sorted(entry["operations"])
    # A text that another language shows differently and that reached no decision the trace knows: whatever the code
    # did with it (`==`, a dictionary, nothing at all) was not asked, so the call counts as not proved.
    asked_of = collections.defaultdict(set)
    for entry in asked.values():
        for operation in entry["operations"]:
            asked_of[operation].add(fold(entry["text"]))
    unasked = collections.defaultdict(lambda: collections.defaultdict(list))
    for operation, texts in reads.items():
        joined_texts = [t for t in asked_of[operation] if t not in texts]
        for folded, text in texts.items():
            if (not has_words(text) or folded in asked_of[operation]
                    or any(re.search(rf"(?<!\w){re.escape(folded)}(?!\w)", t) for t in joined_texts if folded in t)):
                continue
            for locale in LOCALES:
                alternatives = [a for place in sorted(places[(operation, folded)]) for a in tables.find(text, locale, *place)[1]]
                if any(fold(spelling) != folded for spellings in alternatives for spelling in spellings):
                    unasked[operation][locale].append(text)
    with open(args.pairs, "w", encoding="utf-8") as handle:
        json.dump({"logic": canon.app_build(args.app), "rows": {row: sorted(names) for row, names in calls.items()},
                   "unasked": unasked, "compared": {name: sorted(at) for name, at in compared.items()}, "decisions": list(asked.values())}, handle, ensure_ascii=False, indent=1)
    print(f"{len(asked)} decisions in {len(LOCALES)} languages: " + ", ".join(f"{n} {how}" for how, n in counts.most_common()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
