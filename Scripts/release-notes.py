#!/usr/bin/env python3
"""
Scripts/release-notes.py <version>: one release's changelog entry as a GitHub
release body.

    Scripts/release-notes.py 0.2.0 > notes.md
    gh release create 0.2.0 --title "Ollin 0.2.0" --notes-file notes.md --latest

Reads the `## [<version>]` section of CHANGELOG.md and rewrites every relative
link in it to the file at that tag on GitHub, since a release page does not
resolve a relative link the way a page in the repository does. Anchors ride
along; absolute links, mail links, and the link reference lines at the foot
of the file are left alone. Prints how many links it rewrote on stderr, so a
count of zero on an entry that plainly has links reads as the failure it is.

When the tag is already in this clone, every rewritten link is read against
the tree at that tag, and a path that is not there stops the run by name. So
does an anchor the page at that tag does not carry, as a heading or as an
`<a name>` / `<a id>` tag: the link would open the page at its top, with
nothing to say the section is elsewhere. A section rewritten after its
release can name a page that has moved since (a chapter renumbered, a page
split, a heading reworded), and the release page would link nowhere.
"""
import collections
import re
import subprocess
import sys

if len(sys.argv) != 2:
    sys.exit(__doc__.strip())
version = sys.argv[1]
text = open("CHANGELOG.md", encoding="utf-8").read()
match = re.search(r"^## \[" + re.escape(version) + r"\][^\n]*\n(.*?)(?=^## \[|\Z)",
                  text, re.S | re.M)
if not match:
    sys.exit(f"release-notes: CHANGELOG.md has no entry for {version}")
body = match.group(1).strip("\n")
body = re.sub(r"^\[[^\]]+\]: https?://\S+\n?", "", body, flags=re.M).rstrip("\n")

count = 0
tagged = subprocess.run(["git", "rev-parse", "-q", "--verify", f"refs/tags/{version}"],
                        capture_output=True).returncode == 0
missing = []
EXPLICIT_ANCHOR = re.compile(r"<a\s+(?:name|id)=\"([^\"]+)\"")
page_anchors = {}


def slug(heading):
    """The anchor GitHub derives from a heading (the rule Scripts/check-links.sh reads by)."""
    s = re.sub(r"<[^>]+>", "", heading).lower()
    s = re.sub(r"[^\w\s-]", "", s)
    return re.sub(r"\s", "-", s.strip())


def anchors_at_tag(path):
    """Every anchor the page carries in the tree at the tag, or None for a page that is not text."""
    if path not in page_anchors:
        shown = subprocess.run(["git", "show", f"{version}:{path}"], capture_output=True)
        have = None
        if shown.returncode == 0:
            have, seen, fenced = set(), collections.Counter(), False
            for line in shown.stdout.decode("utf-8", "replace").split("\n"):
                if line.lstrip().startswith("```"):
                    fenced = not fenced
                    continue
                if fenced:
                    continue
                have.update(EXPLICIT_ANCHOR.findall(line))
                heading = re.match(r"^#{1,6}\s+(.*?)\s*$", line)
                if heading:
                    s = slug(heading.group(1))
                    have.add(s if not seen[s] else f"{s}-{seen[s]}")
                    seen[s] += 1
        page_anchors[path] = have
    return page_anchors[path]


def absolute(link):
    global count
    label, target = link.group(1), link.group(2)
    if re.match(r"^(https?:|mailto:|#)", target):
        return link.group(0)
    count += 1
    path, _, anchor = target.partition("#")
    if tagged and subprocess.run(["git", "cat-file", "-e", f"{version}:{path.rstrip('/')}"],
                                 capture_output=True).returncode != 0:
        missing.append(target)
    elif tagged and anchor and path.endswith(".md"):
        have = anchors_at_tag(path)
        if have is not None and anchor not in have:
            missing.append(f"{target} (the page is there, the anchor is not)")
    url = f"https://github.com/eaviles/Ollin/blob/{version}/{path}"
    return f"[{label}]({url}#{anchor})" if anchor else f"[{label}]({url})"


body = re.sub(r"\[([^\]]+)\]\(([^)\s]+)\)", absolute, body)
sys.stderr.write(f"release-notes: rewrote {count} relative links\n")
if missing:
    for target in missing:
        sys.stderr.write(f"release-notes: not in the tree at {version}: {target}\n")
    sys.exit(f"release-notes: {len(missing)} link(s) would lead nowhere on the {version} page")
print(body)
