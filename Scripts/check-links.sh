#!/bin/zsh
#
# Scripts/check-links.sh: check that the repository's navigation is real,
# across the Guide, the Docs/ reference, and the root README.
#
#   Scripts/check-links.sh           # check, exit nonzero on any error
#   Scripts/check-links.sh --list    # also print every note, including the quiet ones
#
# The prose navigates by number and by path. Chapters point at each other, the
# footer chain runs through the appendices, Appendix D and the coverage matrix
# key rows to chapters, CAPABILITIES.md points at chapters by section heading,
# Docs pages cross-reference each other, and the reference index's capability
# table is the front door to every Docs page. All of that was once verified by hand,
# which works until something moves; then hundreds of links, image tags and
# chapter tokens go stale at once and nothing notices, because no gate ever
# read them. (This script began life as guide-links.sh, scoped to Guide/; the
# blind spots it grew out of, Docs-to-Docs links and the catalog table, are
# exactly where real breaks hid.)
#
# This is that gate. Twelve checks, in the order a reader would trip over them:
#
#   1. Every relative link target exists, from the file that names it. This
#      now reads every Guide page, every Docs page, the root README, and the
#      changelog, whose old entries link chapters by file name and which the
#      site builds into a page of its own.
#   2. Every `#anchor` resolves to a heading in the file it points at.
#   3. Every <img src> file exists, in Guide pages and in Docs/ pages, which
#      reuse Guide figures by relative path.
#   4. Every image under Guide/Images/ or Docs/Images/ is referenced by some
#      page. Both halves of that rule are in Guide/AUTHORING.md and neither
#      was enforced.
#   5. The footer chain is contiguous, and each Previous/Next title matches the
#      title of the file it points at.
#   6. A chapter's filename number, breadcrumb number and H1 number agree.
#   7. Guide/README.md's contents list matches the files on disk, and the
#      chapter range "How to read it" gives each part is the one the contents
#      list under that part.
#   8. Guide/PLAN.md's status table matches the files on disk.
#   9. Every chapter token names a chapter that exists: `Ch N` in PLAN.md and
#      Appendix D, and `Guide Ch N § *Heading*` in CAPABILITIES.md, where the
#      heading itself has to exist in that chapter.
#  10. Every Docs page is reachable: listed in Docs/README.md's groups, and
#      named at the front (the catalog table at the top of Docs/README.md, or
#      the root README's prose). This is the invariant that once
#      broke silently and orphaned 21 pages; it used to live in CLAUDE.md as a
#      `comm` command somebody had to remember to run.
#  11. Every example is listed in the README that covers it, and every row
#      names a folder that is there. A group README owns the sketches under
#      it, except those a nested README owns instead (which it must link);
#      rows point at `Name/Sketch.swift` or at the folder, and either counts.
#      Nothing checked this, and 102 sketches across eleven groups had
#      shipped with no row by the time anybody looked.
#  12. Every chapter row in Media/media.json is keyed by a chapter on disk and
#      names the picture that chapter opens on. The site finds a chapter's
#      clip by that key and plays it over that picture, so a row left under an
#      old number, or one whose chapter now opens on another sketch, plays
#      nowhere and says nothing: nineteen of thirty-four rows were in that
#      state after two renumberings before anybody looked.
#
# Check 9 is the one worth having. A pointer that carries a section heading
# survives a renumber looking correct and aiming at nothing, and that is
# exactly the failure this repository has already had twice.
#
# Notes are drift that a human should look at rather than a build should block:
# a pointer that names the first half of a heading somebody later extended, or
# a quoted phrase in the coverage matrix that is prose and not a heading.
#
# Guide authoring conventions live in Guide/AUTHORING.md.

cd "$(dirname "$0")/.." || exit 1

emulate -L zsh
setopt no_nomatch

[[ "$1" == "--help" || "$1" == "-h" ]] && { sed -n '3,61p' "$0" | sed 's|^# \?||'; exit 0 }

python3 - "$@" <<'PY'
import pathlib, re, sys, collections

list_notes = "--list" in sys.argv[1:]

GUIDE = pathlib.Path("Guide")
ROOT = pathlib.Path(".")

errors = []
notes = []


def fail(where, msg):
    errors.append(f"{where}: {msg}")


def note(where, msg):
    notes.append(f"{where}: {msg}")


# --------------------------------------------------------------- the corpus
chapters = sorted(GUIDE.glob("[0-9]*.md"))
appendices = sorted(GUIDE.glob("[A-E]-*.md"))
pages = chapters + appendices + [GUIDE / "README.md"]
authoring = [GUIDE / "PLAN.md", GUIDE / "AUTHORING.md"]
docs_pages = sorted(pathlib.Path("Docs").rglob("*.md"))
root_readme = pathlib.Path("README.md")
changelog = pathlib.Path("CHANGELOG.md")
readable = pages + authoring + docs_pages + [root_readme, changelog]

text = {p: p.read_text() for p in readable}
lines = {p: text[p].splitlines() for p in text}

if not chapters:
    print("check-links: no chapter files found", file=sys.stderr)
    sys.exit(2)
if not docs_pages:
    print("check-links: no Docs pages found", file=sys.stderr)
    sys.exit(2)


def chapter_number(path):
    return str(int(path.name[:2]))


numbers = {chapter_number(c): c for c in chapters}


def slug(heading):
    """The anchor GitHub derives from a heading."""
    s = re.sub(r"<[^>]+>", "", heading)
    s = s.lower()
    s = re.sub(r"[^\w\s-]", "", s)
    # One hyphen per space, as GitHub writes it: "Blur & glow" loses its
    # ampersand and keeps both spaces, so its anchor is #blur--glow.
    return re.sub(r"\s", "-", s.strip())


def headings(path):
    out = []
    fenced = False
    for line in lines.get(path, []):
        if line.startswith("```"):
            fenced = not fenced
            continue
        if fenced:
            continue
        m = re.match(r"^(#{1,6})\s+(.*?)\s*$", line)
        if m:
            out.append((len(m.group(1)), m.group(2)))
    return out


# An anchor is either the slug GitHub derives from a heading or an explicit
# `<a name="...">` / `<a id="...">` tag; the Docs pages use the explicit form
# heavily, the Guide the heading form.
EXPLICIT_ANCHOR = re.compile(r"<a\s+(?:name|id)=\"([^\"]+)\"")

anchors = {}
for p in readable:
    seen = collections.Counter()
    have = set()
    for _, h in headings(p):
        s = slug(h)
        have.add(s if not seen[s] else f"{s}-{seen[s]}")
        seen[s] += 1
    fenced = False
    for line in lines[p]:
        if line.lstrip().startswith("```"):
            fenced = not fenced
            continue
        if not fenced:
            have.update(EXPLICIT_ANCHOR.findall(line))
    anchors[p] = have

heading_text = {}
for c in chapters:
    heading_text[chapter_number(c)] = [h for level, h in headings(c) if level >= 2]

title = {}
for c in chapters + appendices:
    for line in lines[c]:
        m = re.match(r"^# (?:(\d+)|Appendix ([A-E]))\.\s+(.+?)\s*$", line)
        if m:
            title[c] = (m.group(1) or m.group(2), m.group(3))
            break

# --------------------------------------------- 1 and 2: links and anchors
LINK = re.compile(r"\[(?:[^\]]*)\]\(([^)\s]+)\)")

for p in readable:
    fenced = False
    for n, line in enumerate(lines[p], 1):
        if line.lstrip().startswith("```"):
            fenced = not fenced
            continue
        if fenced:
            continue
        for target in LINK.findall(line):
            if target.startswith(("http://", "https://", "mailto:")):
                continue
            path_part, _, anchor = target.partition("#")
            if path_part:
                dest = (p.parent / path_part).resolve()
                if not dest.exists():
                    fail(f"{p}:{n}", f"link target does not exist: {target}")
                    continue
                dest = pathlib.Path(dest)
            else:
                dest = p
            if not anchor:
                continue
            try:
                rel = dest.relative_to(pathlib.Path.cwd())
            except ValueError:
                continue
            if rel.suffix != ".md":
                continue
            if rel not in anchors:
                if rel.parts[0] in ("Guide", "Docs"):
                    fail(f"{p}:{n}", f"anchor into an unread file: {target}")
                continue
            if anchor not in anchors[rel]:
                fail(f"{p}:{n}", f"anchor does not resolve: {target}")

# ------------------------------------------------- 3 and 4: the two image rules
IMG = re.compile(r"<img\s+[^>]*src=\"([^\"]+)\"")
# A themed figure's dark sibling rides in a <picture> tag's <source srcset>;
# it rots the same way the <img> beside it does, and it counts as a reference
# for the orphan rule, or every -dark image would be flagged.
SRCSET = re.compile(r"<source\s+[^>]*srcset=\"([^\"]+)\"")

# A figure rendered before the prose around it is written sits in its chapter
# as a comment, `<!-- Figure waiting on its prose: Images/…/Name.jpg … -->`,
# where the picture will go. It holds the image against the orphan rule and is
# listed as a note until the prose replaces it with the picture.
WAITING = re.compile(r"<!--\s*Figure waiting on its prose:\s*(\S+?\.(?:jpg|png|gif))\b")

referenced = set()
# Docs pages reuse Guide figures by relative path, so their <img> tags rot the
# same way a chapter's do when a figure moves; they get the existence check.
for p in pages + docs_pages:
    for n, line in enumerate(lines[p], 1):
        for src in WAITING.findall(line):
            note(f"{p}:{n}", f"figure waiting on its prose: {src}")
        for src in IMG.findall(line) + SRCSET.findall(line) + WAITING.findall(line):
            if src.startswith(("http://", "https://")):
                continue
            dest = (p.parent / src).resolve()
            if not dest.exists():
                fail(f"{p}:{n}", f"image does not exist: {src}")
            else:
                referenced.add(dest)

for image in sorted((GUIDE / "Images").rglob("*")) \
        + sorted(pathlib.Path("Docs/Images").rglob("*")):
    if image.is_file() and image.resolve() not in referenced:
        fail(str(image), "image is not referenced by any page")

# Nearly every figure sketch opens by naming the chapter it serves. That is a
# chapter reference like any other, and it goes stale on a renumber, so it gets
# checked like any other.
for sketch in sorted((GUIDE / "Figures").rglob("*.swift")):
    folder = re.match(r"(\d+)-", sketch.parent.name)
    if not folder:
        continue
    # Only the first mention identifies the figure. A header may name another
    # chapter after it ("the Chapter 11 flock, rebuilt out of light"), and that
    # is a cross-reference, checked below like any other chapter token.
    for n, line in enumerate(sketch.read_text().splitlines(), 1):
        if not line.lstrip().startswith("//"):
            break
        found = re.findall(r"\bChapter (\d+)\b", line)
        if not found:
            continue
        if found[0] != str(int(folder.group(1))):
            fail(f"{sketch}:{n}", f"names Chapter {found[0]}, but sits in chapter {int(folder.group(1))}")
        for other in found[1:] + []:
            if other not in numbers:
                fail(f"{sketch}:{n}", f"cross-references Chapter {other}, which is not a chapter")
        break

# --------------------------------------------------------- 5: the footer chain
FOOTER = re.compile(
    r"^\[Contents\]\(README\.md#contents\)"
    r"(?: · Previous: \[([^\]]+)\]\(([^)]+)\))?"
    r"(?: · Next: \[([^\]]+)\]\(([^)]+)\))?\s*$"
)

order = chapters + appendices
footer_of = {}
for p in order:
    found = [(n, line) for n, line in enumerate(lines[p], 1) if line.startswith("[Contents](README.md#contents)")]
    if len(found) != 1:
        fail(str(p), f"expected exactly one footer line, found {len(found)}")
        continue
    n, line = found[0]
    m = FOOTER.match(line)
    if not m:
        fail(f"{p}:{n}", "footer line does not match the house form")
        continue
    footer_of[p] = (n, m.group(1), m.group(2), m.group(3), m.group(4))


def label_for(path):
    if path not in title:
        return None
    number, name = title[path]
    kind = "Chapter" if number.isdigit() else "Appendix"
    return f"{kind} {number}, {name}"


for i, p in enumerate(order):
    if p not in footer_of:
        continue
    _, prev_label, prev_target, next_label, next_target = footer_of[p]
    for direction, label, target, want in (
        ("Previous", prev_label, prev_target, order[i - 1] if i else None),
        ("Next", next_label, next_target, order[i + 1] if i + 1 < len(order) else None),
    ):
        n = footer_of[p][0]
        if want is None:
            if label is not None:
                fail(f"{p}:{n}", f"{direction} link on the {'first' if not i else 'last'} page")
            continue
        if label is None:
            fail(f"{p}:{n}", f"missing {direction} link, should point at {want.name}")
            continue
        if target != want.name:
            fail(f"{p}:{n}", f"{direction} points at {target}, should be {want.name}")
        expected = label_for(want)
        if expected and label != expected:
            fail(f"{p}:{n}", f"{direction} reads \"{label}\", the target's title is \"{expected}\"")

# ------------------------------- 6: filename, breadcrumb and H1 agree
for c in chapters:
    n = chapter_number(c)
    if lines[c] and f"Chapter {n}</sup>" not in lines[c][0]:
        fail(f"{c}:1", f"breadcrumb does not read Chapter {n}")
    if c not in title:
        fail(str(c), "no `# N. Title` heading found")
    elif title[c][0] != n:
        fail(str(c), f"H1 reads chapter {title[c][0]}, filename says {n}")

for a in appendices:
    letter = a.name[0]
    if lines[a] and f"Appendix {letter}</sup>" not in lines[a][0]:
        fail(f"{a}:1", f"breadcrumb does not read Appendix {letter}")

# ---------------------------------------- 7 and 8: the two chapter listings
readme = text[GUIDE / "README.md"]
listed = set(re.findall(r"\]\((\d\d-[A-Za-z0-9]+\.md)\)", readme))
on_disk = {c.name for c in chapters}
for name in sorted(on_disk - listed):
    fail("Guide/README.md", f"contents list is missing {name}")
for name in sorted(listed - on_disk):
    fail("Guide/README.md", f"contents list names a file that does not exist: {name}")

# The list marker is written out rather than left to markdown's own counting,
# so it can disagree with the file it points at. It reads as the chapter number
# and a reader will quote it, so it has to be the chapter number.
for n, line in enumerate(lines[GUIDE / "README.md"], 1):
    m = re.match(r"^(\d+)\. \*\*\[[^\]]+\]\((\d\d)-[A-Za-z0-9]+\.md\)", line)
    if m and m.group(1) != str(int(m.group(2))):
        fail(f"Guide/README.md:{n}", f"contents entry is numbered {m.group(1)}, the chapter is {int(m.group(2))}")

# "How to read it" names each part's chapters as a range, in lowercase prose
# that no chapter form matches. A split shifts every part after it and a new
# chapter widens the part it joins, and those ranges sat a release behind with
# nothing reading them. Each has to be the first and last chapter the contents
# list under that part's heading.
part_chapters = {}
current_part = None
for line in lines[GUIDE / "README.md"]:
    heading = re.match(r"^### Part ([IVX]+):", line)
    if heading:
        current_part = heading.group(1)
    elif line.startswith("#"):
        current_part = None
    entry = re.match(r"^(\d+)\. \*\*\[", line)
    if entry and current_part:
        part_chapters.setdefault(current_part, []).append(int(entry.group(1)))
for n, line in enumerate(lines[GUIDE / "README.md"], 1):
    m = re.match(r"^- \*\*Part ([IVX]+), chapters (\d+) to (\d+)\.\*\*", line)
    if not m:
        continue
    held = part_chapters.get(m.group(1))
    if not held:
        fail(f"Guide/README.md:{n}", f"Part {m.group(1)} is described here and the contents have no such part")
    elif (int(m.group(2)), int(m.group(3))) != (min(held), max(held)):
        fail(f"Guide/README.md:{n}", f"Part {m.group(1)} is described as chapters {m.group(2)} to {m.group(3)}, "
             f"and the contents list {min(held)} to {max(held)} under it")

# A row still at `not started` is a chapter the plan has reserved and nobody
# has written yet, so it is the one row allowed to name a file that is not
# there. Every other row has to match something on disk, and every file on disk
# has to have a row.
plan = text[GUIDE / "PLAN.md"]
status = dict(re.findall(r"^\|[^|]*\|\s*`([^`]+\.md)`\s*\|\s*([^|]+?)\s*\|", plan, re.M))
expected_status = on_disk | {a.name for a in appendices}
for name in sorted(expected_status - set(status)):
    fail("Guide/PLAN.md", f"status table is missing {name}")
for name in sorted(set(status) - expected_status):
    if status[name] != "not started":
        fail("Guide/PLAN.md", f"status table says {name} is `{status[name]}`, but the file does not exist")

# --------------------------------------------- 9: every chapter token resolves
for label, path in (("PLAN", GUIDE / "PLAN.md"), ("Appendix D", GUIDE / "D-CompleteToolbox.md")):
    for n, line in enumerate(lines[path], 1):
        for token in re.findall(r"\bCh\.? *(\d+)", line):
            if token not in numbers:
                fail(f"{path}:{n}", f"names Ch {token}, which is not a chapter")

# A pointer reads `Guide Ch 17 § *A heading*`, or `§§ *One* + *Another*`, and it
# may chain (`§ *One* + § *Another*`). The binding has to be tight, because `§`
# is how this repository points into every document: `ARCHITECTURE.md § *X*` and
# `Docs §§ *Y*` sit in the same sentence as a chapter pointer, and a loose read
# hands their headings to the chapter. So a `§` counts only when `Ch N` is the
# thing immediately before it. The run then ends at the first thing that is not
# another italic joined by `+`, `/` or a comma, since everything past that is
# ordinary prose that happens to carry emphasis.
SEGMENT = re.compile(r"\*{0,2}Ch\.? *(\d+)\*{0,2}\s*§{1,2}\s*")
ITALIC = re.compile(r"\s*\*([^*]{2,140})\*")
JOIN = re.compile(r"\s*(?:\([^)]*\))?\s*(?:\+|/|,)\s*(?:§{1,2}\s*)?")


def pointed_headings(line, at):
    """The headings a `§` at this offset points at, and where the run ends."""
    found = []
    while True:
        m = ITALIC.match(line, at)
        if not m:
            return found
        found.append(m.group(1))
        at = m.end()
        j = JOIN.match(line, at)
        if not j:
            return found
        at = j.end()


for source in (pathlib.Path("CAPABILITIES.md"), pathlib.Path("CLAUDE.md"), pathlib.Path("DESIGN-NOTES.md")):
    if not source.exists():
        continue
    for n, line in enumerate(source.read_text().splitlines(), 1):
        for token in re.findall(r"Guide Ch\.? *(\d+)", line):
            if token not in numbers:
                fail(f"{source}:{n}", f"names Guide Ch {token}, which is not a chapter")
        for m in SEGMENT.finditer(line):
            chapter = m.group(1)
            if chapter not in numbers:
                continue
            pool = heading_text[chapter]
            for quoted in pointed_headings(line, m.end()):
                if quoted in pool:
                    continue
                longer = [h for h in pool if h.startswith(quoted + ":")]
                if longer:
                    note(f"{source}:{n}", f"Ch {chapter} § *{quoted}* names only the front of \"{longer[0]}\"")
                else:
                    fail(f"{source}:{n}", f"Ch {chapter} § *{quoted}* is not a heading in chapter {chapter}")

# Coverage-matrix Depth cells quote headings too, but they also quote ordinary
# prose, so a miss here is a note rather than an error.
inside = False
for n, line in enumerate(lines[GUIDE / "PLAN.md"], 1):
    if line.startswith("## Feature-coverage matrix"):
        inside = True
        continue
    if inside and line.startswith("## "):
        break
    if not inside or not line.startswith("| ") or re.match(r"^\|[- ]*-", line) or line.startswith("| Capability"):
        continue
    cells = line.split("|")
    if len(cells) < 4:
        continue
    home, depth = cells[2].strip(), cells[3].strip()
    pool = []
    for token in re.findall(r"Ch\.? *(\d+)", home):
        pool += heading_text.get(token, [])
    if not pool:
        continue
    for quoted in re.findall(r"\"([^\"]{4,140})\"", depth):
        # Headings are sentence case, so a quote opening lower case is prose.
        if quoted in pool or not quoted[:1].isupper():
            continue
        longer = [h for h in pool if h.startswith(quoted + ":")]
        if longer:
            note(f"Guide/PLAN.md:{n}", f"\"{quoted}\" names only the front of \"{longer[0]}\"")
        else:
            note(f"Guide/PLAN.md:{n}", f"\"{quoted}\" is not a heading in {home}")

# ------------- 10: every Docs page is reachable from the reference index
#
# Every Docs page has two ways in from the front. The groups of Docs/README.md
# list every page by area with one line each (the flat index). And the front
# names it by what it is for: the catalog table under the `### The catalog`
# heading at the top of Docs/README.md, or the root README's own prose, which
# still links the pages its sections talk about (the tools, the concept pages,
# the export formats). A page missing from the index, or named nowhere at the
# front, is invisible to a reader arriving there. Index files are exempt:
# they are the doors, not the rooms.
index_path = pathlib.Path("Docs/README.md")
catalog_block, group_block, inside = [], [], False
for line in lines[index_path]:
    if line.startswith("### "):
        inside = line.strip() == "### The catalog"
    (catalog_block if inside else group_block).append(line)
if not catalog_block:
    fail("Docs/README.md", "has no `### The catalog` section; the capability table lives there")

def docs_links(block):
    return {re.sub(r"^\./", "", t) for t in re.findall(r"\]\(([^)#\s]+\.md)", "\n".join(block))}

catalog_links = docs_links(catalog_block)
index_links = docs_links(group_block)
root_links = re.findall(r"\]\((Docs/[^)#\s]+\.md)", text[root_readme])
front_links = catalog_links | {t[len("Docs/"):] for t in root_links}
if "Docs/README.md" not in root_links:
    fail("README.md", "does not link Docs/README.md, the door to the reference")

for page in docs_pages:
    if page.name == "README.md":
        continue
    rel = str(page.relative_to("Docs"))
    if rel not in front_links:
        fail("Docs/README.md", f"neither the catalog nor the root README links {rel}")
    if rel not in index_links:
        fail("Docs/README.md", f"the groups do not list {rel}")


# ------------------------- 11: every example is listed where a reader looks
#
# Examples/ is a second navigation tree, and nothing read it: an example
# shipped, its folder appeared, and the group README stayed as it was. A
# README owns every sketch folder beneath it, except the ones a nested README
# owns instead, which it links rather than lists (that is how Recreations
# delegates to a page per artist and how the groups hang off Examples/README).
# A row may point at `Name/Sketch.swift` or at the folder; both are in use.
examples = pathlib.Path("Examples")
for readme in sorted(examples.rglob("README.md")):
    home = readme.parent
    links = set()
    for target in re.findall(r"\]\(([^)#\s]+)\)", readme.read_text()):
        if target.startswith(("http", "..", "/")):
            continue
        links.add(target.rstrip("/").removesuffix("/Sketch.swift"))
    delegated = {nested.parent for nested in home.glob("*/README.md")}
    owned = {d.relative_to(home).as_posix() for d in delegated}
    for sketch in home.rglob("Sketch.swift"):
        folder = sketch.parent
        if any(folder == d or d in folder.parents for d in delegated):
            continue
        owned.add(folder.relative_to(home).as_posix())
    for item in sorted(owned):
        if item not in links:
            fail(str(readme), f"nothing links {item}")
    for link in sorted(links):
        if not (home / link).exists():
            fail(str(readme), f"links {link}, which is not there")

# --------------------- 12: a counted claim matches what it counts
#
# A catalog row may say how many of a thing there are ("Sixty-nine techniques,
# listed in full below"), and the root README repeats that number in its pitch.
# Nothing read either against the thing it counts, so the technique count sat
# at sixty-six while the catalog had grown past it, on the two pages a stranger
# reads first. A number on the front door drifts in silence, because every
# other gate here reads names and links rather than arithmetic.
UNITS = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight",
         "nine", "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen",
         "sixteen", "seventeen", "eighteen", "nineteen"]
TENS = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy",
        "eighty", "ninety"]


def spelled(n):
    """`69` as `sixty-nine`, up to 99."""
    if n < 20:
        return UNITS[n]
    return TENS[n // 10] + ("-" + UNITS[n % 10] if n % 10 else "")


COUNT_WORD = re.compile(r"\b(" + "|".join(
    sorted({w for w in UNITS[1:] + TENS[2:] if w} |
           {spelled(n) for n in range(20, 100)}, key=len, reverse=True)) + r")\b",
    re.IGNORECASE)
SPOKEN = {spelled(n): n for n in range(1, 100)}


def block_under(path, heading):
    """The lines under `#### heading`, up to the next heading of any depth."""
    out, inside = [], False
    for line in lines[path]:
        if line.startswith("#"):
            if inside:
                break
            inside = line.strip().lower() == heading.lower()
            continue
        if inside:
            out.append(line)
    return out


# Each catalog row is `| [**Name**](target) | description |`. A row whose
# description opens on a number is counted against the block it points the
# reader at, and the pages in that block are counted by path, so a second link
# at one page's own heading is still one technique.
for row in catalog_block:
    cells = [c.strip() for c in row.strip().strip("|").split("|")]
    if len(cells) < 2:
        continue
    name = re.search(r"\[\*\*(.+?)\*\*\]\(([^)]+)\)", cells[0])
    said = COUNT_WORD.match(cells[1])
    if not (name and said and "listed in full below" in cells[1]):
        continue
    label, target = name.group(1), re.sub(r"^\./", "", name.group(2))
    listed = block_under(index_path, "#### " + label)
    if not listed:
        fail("Docs/README.md", f"the {label} row says `listed in full below`, "
                               f"and there is no `#### {label}` block")
        continue
    counted = len({re.sub(r"#.*", "", t) for t in
                   re.findall(r"\]\(([^)\s]+\.md[^)\s]*)\)", "\n".join(listed))})
    claimed = SPOKEN.get(said.group(1).lower())
    if claimed != counted:
        fail("Docs/README.md", f"the {label} row says {said.group(1)}, "
                               f"and the block under it lists {counted} "
                               f"({spelled(counted)})")
    # The root README pitches the same catalog by linking the same page. If it
    # spells a number while doing so, it is the same number.
    for pitch in re.findall(r"\[([^\]]*)\]\(Docs/" + re.escape(target) + r"\)",
                            text[root_readme]):
        echoed = COUNT_WORD.search(pitch)
        if echoed and SPOKEN.get(echoed.group(1).lower()) != counted:
            fail("README.md", f"says `{pitch}`, and the catalog lists "
                              f"{counted} ({spelled(counted)})")


# The root README also says how many sketches there are, in hundreds, in the
# sentence that links their listing ("More than six hundred runnable sketches
# live in `Examples/`"). It said five hundred a screen below a card that
# counted 680 for itself. The claim is read against the sketches on disk:
# "more than N hundred" holds from N hundred and one to the next hundred, so
# the sentence is rewritten once per hundred and never in between, and a
# number written in digits there has to be the count itself.
sketch_count = len(list(examples.rglob("Sketch.swift")))
HUNDREDS = re.compile(r"\b(?:(more than|over|nearly|almost|about)\s+)?(" +
                      "|".join(UNITS[1:10]) + r")\s+hundred\b", re.IGNORECASE)
for sentence in re.split(r"(?<=[.!?])\s+", text[root_readme]):
    if "](Examples/README.md)" not in sentence and "](Examples/)" not in sentence:
        continue
    if not re.search(r"\bsketch(es)?\b", sentence):
        continue
    for said in HUNDREDS.finditer(sentence):
        floor = UNITS.index(said.group(2).lower()) * 100
        hedge = (said.group(1) or "").lower()
        if hedge in ("more than", "over"):
            holds = floor < sketch_count <= floor + 100
        elif hedge in ("nearly", "almost"):
            holds = floor - 100 < sketch_count < floor
        else:
            holds = abs(sketch_count - floor) < 50
        if not holds:
            fail("README.md", f"says `{said.group(0)}` runnable sketches, and "
                              f"Examples/ holds {sketch_count}")
    for digits in re.findall(r"\b(\d{3,})\s+(?:runnable\s+)?sketches\b", sentence):
        if int(digits) != sketch_count:
            fail("README.md", f"says {digits} sketches, and Examples/ holds "
                              f"{sketch_count}")


# ------------------------- 12: a chapter's clip is keyed to the chapter it plays in
# The site looks a chapter's clip up by the chapter's stem and swaps it in for
# the first picture on the page when the row names that picture. A row under a
# stem no chapter has, or naming a picture the chapter no longer opens on,
# matches nothing, and the page shows its still with no word said.
import json
manifest_path = ROOT / "Media" / "media.json"
if manifest_path.exists():
    stems = {c.stem: c for c in chapters}
    for key, row in sorted(json.loads(manifest_path.read_text()).get("chapters", {}).items()):
        where = f"Media/media.json: chapters[{key}]"
        if key not in stems:
            fail(where, "no chapter has this stem; the site finds a chapter's clip by its stem "
                        "(Scripts/guide-renumber.sh moves these rows with the chapters)")
            continue
        opening = re.search(r'<img src="([^"]+)"', text[stems[key]])
        if not opening:
            fail(where, f"{stems[key]} opens on no picture for the clip to play over")
        elif opening.group(1) != row.get("still"):
            fail(where, f"names {row.get('still')}, and {stems[key]} opens on {opening.group(1)}; "
                        f"record the chapter again (Scripts/guide-clips.sh {key[:2]}) or drop the row")


# ------------------------------------------------------------------- report
for message in notes if list_notes else notes[:12]:
    print(f"check-links: note: {message}")
if notes and not list_notes and len(notes) > 12:
    print(f"check-links: note: {len(notes) - 12} more, run with --list")

for message in errors:
    print(f"check-links: {message}", file=sys.stderr)

sketches = sketch_count
print(
    f"check-links: {len(pages)} Guide pages, {len(docs_pages)} Docs pages, "
    f"{len(chapters)} chapters, {len(referenced)} images, {sketches} examples, "
    f"{len(errors)} errors, {len(notes)} notes"
)
sys.exit(1 if errors else 0)
PY
