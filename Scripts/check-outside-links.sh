#!/bin/zsh
#
# Scripts/check-outside-links.sh: read every link that leaves the repository
# and report the ones that no longer answer.
#
#   Scripts/check-outside-links.sh             # read them all; exit nonzero on a dead one
#   Scripts/check-outside-links.sh --list      # also name each link that would not say
#   Scripts/check-outside-links.sh --media     # also read the project's own media host
#   Scripts/check-outside-links.sh <files...>  # only the links in these files
#   Scripts/check-outside-links.sh --selftest  # prove a dead link goes red, with no network
#
# Scripts/check-links.sh checks the repository's own navigation and skips
# everything that starts with http, so a source a credit points at can move or
# close and nothing says so. The credits are the public record of where each
# technique and each recreated work comes from, and a credit whose link is dead
# has stopped being one.
#
# What is read: every Docs page, every Guide page, every README under
# Examples/ (the artist pages among them), the root README, ATTRIBUTION.md,
# THIRD-PARTY-NOTICES.md, the changelog, and the comment lines of every
# example sketch, where a sketch's header names its source. A link inside a
# code fence or a code span is an example of a link and is not read; neither
# is a placeholder host (localhost, a .local name, example.org). The project's
# own media host is left out unless --media asks, since Media/media.json is
# the record of what is there.
#
# Three answers, and only one of them fails the run:
#
#   alive          the page answered, at the address or after its redirects.
#                  A DOI counts as alive when the resolver knows it, whatever
#                  the publisher then says to a script.
#   dead           the page is gone (404 or 410), the host has no address, or
#                  nothing listens there. These are listed by file and line,
#                  and the run exits 1.
#                  A host that answers one link and refuses the connection
#                  for another is there, and has stopped taking this reader
#                  (an archive does that after a few requests). Those links
#                  are asked again slowly, and one still refused would not
#                  say. A host that refuses every link is down or gone.
#   would not say  a refusal (401, 403, 429), a server error, a timeout, a
#                  certificate the system does not trust. Many sites refuse
#                  anything that is not a browser, so this is not evidence the
#                  page is gone. Counted, named under --list, never a failure.
#
# A link that reads as dead from a script and is known to open in a browser,
# or a dead one kept on purpose, is listed with its reason in
# Scripts/check-outside-links-allow.txt. A line there whose link is no longer
# in the corpus fails the run, and so does one whose link answers again, so
# the list cannot outlive what it excuses.
#
# This is a milestone check, never a per-commit gate: it takes minutes, it
# needs the network, and its answer changes with the outside world and not
# with the diff. `Scripts/preflight.sh --milestone` runs it. With no network
# it exits 77, which preflight reports as NOT RUN.
#
# Each host is asked one link at a time with a pause between them, and hosts
# are asked side by side, so no site sees more than a slow reader would send.
# Nothing about this machine or its user goes into a request.

cd "$(dirname "$0")/.." || exit 1

emulate -L zsh
setopt no_nomatch

[[ "$1" == "--help" || "$1" == "-h" ]] && { sed -n '3,58p' "$0" | sed -E 's|^# ?||'; exit 0 }

python3 - "$@" <<'PY'
import collections, concurrent.futures, http.client, http.server, pathlib, re
import socket, ssl, sys, tempfile, threading, time, urllib.error, urllib.parse, urllib.request

ALLOW = pathlib.Path("Scripts/check-outside-links-allow.txt")
OWN_MEDIA = "media.ollin.art"
AGENT = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
         "(KHTML, like Gecko) Version/17.0 Safari/605.1.15")
TIMEOUT = 20
PAUSE = 0.3          # between two links on one host
SLOW_WAIT = 45.0     # before asking again the links a host refused after answering others
SLOW_PAUSE = 6.0     # between two of those
REFUSED = "nothing listens there"
HOSTS_AT_ONCE = 12
RESOLVERS = {"doi.org", "dx.doi.org"}

URL = re.compile(r"https?://[^\s<>\"'`\\]+")
# A page that quotes a link inside angle brackets written as entities (a
# license's own text) ends the link where the entity begins.
ENTITY = re.compile(r"&(?:gt|lt|quot|#6[02]|#34);?")
FENCE = re.compile(r"^\s*(```|~~~)")
SPAN = re.compile(r"`[^`]*`")


# ------------------------------------------------------------------ reading
def corpus():
    """Every file whose outside links are read."""
    files = []
    for top in ("Docs", "Guide"):
        files += sorted(pathlib.Path(top).rglob("*.md"))
    for path in sorted(pathlib.Path("Examples").rglob("*")):
        if ".build" in path.parts:
            continue
        if path.suffix == ".md" or path.suffix == ".swift":
            files.append(path)
    for name in ("README.md", "ATTRIBUTION.md", "THIRD-PARTY-NOTICES.md", "CHANGELOG.md"):
        if pathlib.Path(name).exists():
            files.append(pathlib.Path(name))
    return files


def trimmed(url):
    """A link as it was meant, without the punctuation of the sentence around it."""
    url = ENTITY.split(url)[0]
    while url:
        last = url[-1]
        if last in ".,;:!?*_|":
            url = url[:-1]
        elif last == ")" and url.count("(") < url.count(")"):
            url = url[:-1]
        elif last == "]" and url.count("[") < url.count("]"):
            url = url[:-1]
        elif last == "}" and url.count("{") < url.count("}"):
            url = url[:-1]
        else:
            break
    return url


def links_in(path, text=None):
    """(line number, url) for each outside link a file's prose carries."""
    text = path.read_text(errors="replace") if text is None else text
    found = []
    fenced = False
    swift = path.suffix == ".swift"
    for number, line in enumerate(text.splitlines(), 1):
        if swift:
            if not line.lstrip().startswith("//"):
                continue                       # only what a comment says
        else:
            if FENCE.match(line):
                fenced = not fenced
                continue
            if fenced:
                continue
            line = SPAN.sub(" ", line)
        for match in URL.finditer(line):
            url = trimmed(match.group(0))
            if "\\(" in url or "…" in url or "..." in url:
                continue                       # a pattern, not an address
            found.append((number, url))
    return found


def placeholder(host):
    host = host.split(":")[0].lower()
    return (host in ("localhost", "0.0.0.0", "example.com", "example.org", "example.net")
            or host.startswith("127.")
            or host.endswith((".local", ".example", ".invalid", ".test", ".localhost")))


# ----------------------------------------------------------------- asking
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


plain = urllib.request.build_opener()
unfollowed = urllib.request.build_opener(NoRedirect)


def ask(url):
    """('alive' | 'dead' | 'unsure', what was seen) for one link, asked once."""
    parts = urllib.parse.urlsplit(url)
    host = (parts.hostname or "").lower()
    request = urllib.request.Request(url.split("#")[0], headers={
        "User-Agent": AGENT,
        "Accept": "text/html,application/xhtml+xml,*/*;q=0.8",
        "Accept-Language": "en",
    })
    opener = unfollowed if host in RESOLVERS else plain
    try:
        with opener.open(request, timeout=TIMEOUT) as response:
            return "alive", str(response.status)
    except urllib.error.HTTPError as error:
        code = error.code
        if host in RESOLVERS and 300 <= code < 400:
            return "alive", f"{code}, the resolver knows it"
        if code in (404, 410):
            return "dead", str(code)
        wait = error.headers.get("Retry-After") if error.headers else None
        return "unsure", f"{code}" + (f" retry-after {wait}" if wait else "")
    except urllib.error.URLError as error:
        reason = error.reason
        if isinstance(reason, socket.gaierror):
            return "dead", "the host has no address"
        if isinstance(reason, ConnectionRefusedError):
            return "dead", REFUSED
        if isinstance(reason, (socket.timeout, TimeoutError)):
            return "unsure", "no answer in time"
        if isinstance(reason, ssl.SSLError):
            return "unsure", "a certificate the system does not trust"
        return "unsure", str(reason)[:80]
    except (socket.timeout, TimeoutError):
        return "unsure", "no answer in time"
    except (http.client.HTTPException, ConnectionError, OSError, ValueError) as error:
        return "unsure", f"{type(error).__name__}: {str(error)[:60]}"


def ask_patiently(url):
    """One link, with a second try for an answer that might be the moment's."""
    verdict, seen = ask(url)
    if verdict == "alive":
        return verdict, seen
    pause = 2.0
    match = re.search(r"retry-after (\d+)", seen)
    if match:
        pause = min(30.0, float(match.group(1)))
    time.sleep(pause)
    again, seen_again = ask(url)
    if again == "alive":
        return again, seen_again
    # Dead only when both tries say so: one refusal beside one 404 is unsure.
    if verdict == "dead" and again == "dead":
        return "dead", seen_again
    return "unsure", seen_again if again == "unsure" else seen


def ask_host(urls, ask_one=None, wait=time.sleep):
    ask_one = ask_one or ask_patiently
    out = {}
    for index, url in enumerate(urls):
        if index:
            wait(PAUSE)
        out[url] = ask_one(url)
    # A host that gave an answer to one link and refused the connection for
    # another is there: it has stopped taking this reader. Those are asked
    # again, slowly, and one still refused is not a page that is gone.
    refused = [url for url, answer in out.items() if answer == ("dead", REFUSED)]
    if refused and any(seen[:1].isdigit() for _, seen in out.values()):
        wait(SLOW_WAIT)
        for index, url in enumerate(refused):
            if index:
                wait(SLOW_PAUSE)
            answer = ask_one(url)
            out[url] = ("unsure", "the host answers, and refused this one") if answer == ("dead", REFUSED) else answer
    return out


def ask_all(urls):
    by_host = collections.defaultdict(list)
    for url in sorted(urls):
        by_host[urllib.parse.urlsplit(url).netloc.lower()].append(url)
    answers = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=HOSTS_AT_ONCE) as pool:
        for result in pool.map(ask_host, by_host.values()):
            answers.update(result)
    return answers


def online():
    """Whether anything outside answers at all."""
    for probe in ("https://github.com", "https://www.wikipedia.org"):
        try:
            with plain.open(urllib.request.Request(probe, headers={"User-Agent": AGENT}),
                            timeout=TIMEOUT):
                return True
        except urllib.error.HTTPError:
            return True
        except Exception:
            continue
    return False


# ---------------------------------------------------------------- the run
def allowed():
    """url -> reason, from the allow file."""
    out = {}
    if not ALLOW.exists():
        return out
    for line in ALLOW.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        url, _, reason = line.partition("#")
        out[url.strip()] = reason.strip()
    return out


def check(files, read_media=False, read_placeholders=False, excused=None, quiet=False):
    """Read the links in `files`. Returns (dead, unsure, counts, read, revived): dead
    and unsure as lists of (where, url, seen), read the set of links asked, and
    revived the excused links that answered."""
    excused = excused or {}
    places = collections.defaultdict(list)       # url -> ["file:line", ...]
    media = 0
    for path in files:
        for number, url in links_in(path):
            host = urllib.parse.urlsplit(url).netloc.lower()
            if not host:
                continue
            if not read_placeholders and placeholder(host):
                continue
            if host == OWN_MEDIA and not read_media:
                media += 1
                continue
            places[url].append(f"{path}:{number}")
    if not quiet:
        left = f" ({media:,} to the project's own media host not read)" if media else ""
        print(f"check-outside-links: {len(places):,} links in {len(files):,} files{left}")
    answers = ask_all(places.keys())
    dead, unsure = [], []
    for url in sorted(places):
        verdict, seen = answers[url]
        if verdict == "dead" and url not in excused:
            dead += [(where, url, seen) for where in places[url]]
        elif verdict == "unsure":
            unsure += [(where, url, seen) for where in places[url]]
    counts = collections.Counter(verdict for verdict, _ in answers.values())
    revived = sorted(url for url in excused if url in answers and answers[url][0] == "alive")
    return dead, unsure, counts, set(places), revived


def selftest():
    """A dead link goes red, a live one does not, and neither needs the network."""
    class Stand(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/alive" or self.path.startswith("/wiki/"):
                self.send_response(200); self.end_headers(); self.wfile.write(b"here")
            elif self.path == "/moved":
                self.send_response(301); self.send_header("Location", "/alive"); self.end_headers()
            elif self.path == "/refuses":
                self.send_response(403); self.end_headers()
            else:
                self.send_response(404); self.end_headers()

        def log_message(self, *args):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Stand)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    closed = socket.socket()
    closed.bind(("127.0.0.1", 0))
    nothing = f"http://127.0.0.1:{closed.getsockname()[1]}/page"
    closed.close()                               # the port is free again, and nothing listens

    failures = []

    def expect(condition, what):
        if not condition:
            failures.append(what)

    with tempfile.TemporaryDirectory() as folder:
        page = pathlib.Path(folder) / "page.md"
        page.write_text("\n".join([
            f"A page that is there: [alive]({base}/alive).",
            f"One that moved: <{base}/moved>.",
            f"One with a parenthesis: [title]({base}/wiki/Name_(artist)), and more.",
            f"One that is gone: {base}/gone.",
            f"One nobody serves: {nothing}",
            f"One that refuses a script: {base}/refuses",
            "```",
            f"curl {base}/fenced-and-gone",
            "```",
            f"A span: `{base}/spanned-and-gone` is an example.",
        ]))
        sketch = pathlib.Path(folder) / "Sketch.swift"
        sketch.write_text("\n".join([
            f"//  Ported from a sketch, {base}/header-gone",
            f'let feed = "{base}/string-gone"',
        ]))

        seen = [url for _, url in links_in(page)]
        expect(f"{base}/wiki/Name_(artist)" in seen, "a link with its own parenthesis is read whole")
        expect(f"{base}/gone" in seen and f"{base}/gone." not in seen, "a sentence's full stop is not the link's")
        expect(not any("fenced" in url or "spanned" in url for url in seen), "a fence and a span are not read")
        expect([url for _, url in links_in(sketch)] == [f"{base}/header-gone"],
               "a sketch gives its comments' links and not its strings'")

        global PAUSE
        PAUSE = 0
        dead, unsure, counts, _, _ = check([page, sketch], read_placeholders=True, quiet=True)
        dead_urls = {url for _, url, _ in dead}
        expect(dead_urls == {f"{base}/gone", nothing, f"{base}/header-gone"},
               f"the dead are the gone page, the closed port, and the header's link (read {sorted(dead_urls)})")
        expect({url for _, url, _ in unsure} == {f"{base}/refuses"}, "a refusal is not a death")
        expect(counts["alive"] == 3, f"three links are alive (read {counts['alive']})")
        expect(any(where.endswith("page.md:4") for where, _, _ in dead), "a dead link is named by file and line")

        dead, _, _, _, revived = check([page, sketch], read_placeholders=True, quiet=True,
                                       excused={f"{base}/gone": "kept", nothing: "kept",
                                                f"{base}/header-gone": "kept", f"{base}/alive": "kept"})
        expect(not dead, "an excused link is not reported")
        expect(revived == [f"{base}/alive"], f"an excused link that answers is named (read {revived})")

        # A host that answers one link and refuses another is asked again, and
        # a link still refused is not dead; a host that refuses all of them is.
        asked = collections.Counter()

        def pushed_back(url):
            asked[url] += 1
            if url == "a":
                return "alive", "200"
            if url == "b":
                return ("dead", REFUSED) if asked[url] == 1 else ("alive", "200")
            return "dead", REFUSED

        settled = ask_host(["a", "b", "c"], ask_one=pushed_back, wait=lambda seconds: None)
        expect(settled["b"] == ("alive", "200"), "a link refused after a burst is asked again")
        expect(settled["c"][0] == "unsure", "a link a live host keeps refusing is not dead")
        down = ask_host(["c", "d"], ask_one=pushed_back, wait=lambda seconds: None)
        expect(all(answer == ("dead", REFUSED) for answer in down.values()), "a host that refuses every link is dead")

        quoted = pathlib.Path(folder) / "license.md"
        quoted.write_text(f"See &lt;{base}/alive&gt; and &quot;{base}/alive&quot;.")
        expect([url for _, url in links_in(quoted)] == [f"{base}/alive"] * 2,
               "a link quoted between entities ends where the entity begins")

        alive_only = pathlib.Path(folder) / "alive.md"
        alive_only.write_text(f"[alive]({base}/alive)")
        dead, unsure, _, _, _ = check([alive_only], read_placeholders=True, quiet=True)
        expect(not dead and not unsure, "a page of live links is clean")

        expect(placeholder("localhost:9000") and placeholder("your-mac.local:9330")
               and placeholder("example.org") and not placeholder("github.com"),
               "placeholder hosts are known, and a real host is not one")

    server.shutdown()
    if failures:
        for failure in failures:
            print(f"check-outside-links: selftest FAILED: {failure}", file=sys.stderr)
        return 1
    print("check-outside-links: selftest passed (a gone page, a closed port, and a sketch header's dead "
          "link go red; a refusal, a redirect, a fence, and a span do not)")
    return 0


def main(arguments):
    if "--selftest" in arguments:
        return selftest()
    list_unsure = "--list" in arguments
    read_media = "--media" in arguments
    named = [pathlib.Path(a) for a in arguments if not a.startswith("--")]
    files = named or corpus()
    missing = [str(p) for p in files if not p.exists()]
    if missing:
        print(f"check-outside-links: no such file: {', '.join(missing)}", file=sys.stderr)
        return 2
    if not online():
        print("check-outside-links: nothing outside answers from here, so no link was read", file=sys.stderr)
        return 77

    excused = allowed()
    dead, unsure, counts, read, revived = check(files, read_media=read_media, excused=excused)

    # A burst of dead hosts can be the network going away mid-run.
    if dead and not online():
        print("check-outside-links: the network went away during the run, so its answers are not kept",
              file=sys.stderr)
        return 77

    status = 0
    if dead:
        print(f"\ncheck-outside-links: DEAD ({len({url for _, url, _ in dead})} links, {len(dead)} places)",
              file=sys.stderr)
        for where, url, seen in sorted(dead):
            print(f"  {where}: {url} ({seen})", file=sys.stderr)
        status = 1
    if not named:
        stale = sorted(url for url in excused if url not in read)
        if stale:
            print(f"\ncheck-outside-links: {ALLOW} excuses links nothing names any more; take the lines out:",
                  file=sys.stderr)
            for url in stale:
                print(f"  {url}", file=sys.stderr)
            status = 1
    if revived:
        print(f"\ncheck-outside-links: {ALLOW} excuses links that answer again; take the lines out:",
              file=sys.stderr)
        for url in revived:
            print(f"  {url}", file=sys.stderr)
        status = 1
    if unsure:
        links = len({url for _, url, _ in unsure})
        if list_unsure:
            print(f"\ncheck-outside-links: would not say ({links} links)")
            for where, url, seen in sorted(unsure):
                print(f"  {where}: {url} ({seen})")
        else:
            print(f"check-outside-links: {links} links would not say (a refusal, a timeout); --list names them")
    kept = sum(1 for url in excused if url in read)
    print(f"check-outside-links: {counts['alive']:,} alive, {counts['dead']:,} dead"
          + (f" ({kept} of them excused)" if kept else "")
          + f", {counts['unsure']:,} would not say")
    return status


sys.exit(main(sys.argv[1:]))
PY
