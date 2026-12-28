# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Jaxxen

"""Runs the scripts of .github/workflows/update.yml against a stand-in for GitHub and llm-agents.nix."""

import base64
import gzip
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

BOT = "github-actions[bot]"
BASE = "b" * 40
HOUR = 60 * 60
NOW = int(time.time())
AGENTS = "numtide/llm-agents.nix"


class NotFound(Exception):
    pass


def digest(data):
    return hashlib.sha1(json.dumps(data, sort_keys=True).encode()).hexdigest()


def revision(name):
    """A revision of llm-agents.nix, told apart by its name."""
    return hashlib.sha1(name.encode()).hexdigest()


def nar_hash(name):
    return "sha256-" + base64.b64encode(hashlib.sha256(name.encode()).digest()).decode()


def ancestors(commits, sha):
    """The commit itself, and everything it builds on."""
    found, waiting = set(), [sha]
    while waiting:
        commit = waiting.pop()
        if commit not in found:
            found.add(commit)
            waiting += commits[commit]["parents"]
    return found


def github(state, method, path, fields):
    """The parts of GitHub's REST API that the scripts use, for the repository o/r."""
    path, _, query = path.partition("?")
    refs, commits, pulls, trees = state["refs"], state["commits"], state["pulls"], state["trees"]
    path = path.removeprefix("repos/o/r/")
    if match := re.fullmatch(r"git/refs?/heads/(.*)", path):
        name = match[1]
        if name not in refs:
            raise NotFound
        if method == "GET":
            return {"object": {"sha": refs[name]}}
        if method == "DELETE":
            del refs[name]
            for pull in pulls.values():
                if pull["head"] == name and pull["state"] == "open":
                    pull["state"] = "closed"
            return {}
        if fields["force"] is not True and refs[name] not in ancestors(commits, fields["sha"]):
            sys.exit("Update is not a fast forward (HTTP 422)")
        refs[name] = fields["sha"]
        for pull in pulls.values():
            if pull["base"] == name and refs.get(pull["head"]) in ancestors(commits, refs[name]):
                pull["state"], pull["merged"] = "closed", True
        return {}
    if path == "git/refs":
        name = fields["ref"].removeprefix("refs/heads/")
        assert name not in refs, "Reference already exists (HTTP 422)"
        refs[name] = fields["sha"]
        return {}
    if path == "git/trees":
        files = {**trees[fields["base_tree"]]}
        for item in fields["tree"]:
            files[item["path"]] = [item["mode"], item["content"]]
        trees[digest(files)] = files
        return {"sha": digest(files)}
    if match := re.fullmatch(r"git/trees/(.*)", path):
        assert query == "recursive=1"
        files = trees[commits[refs.get(match[1], match[1])]["tree"]]
        entries = [{"path": name, "mode": mode, "sha": digest(text)} for name, (mode, text) in files.items()]
        return {"truncated": False, "tree": [{**entry, "type": "blob"} for entry in entries]}
    if path == "git/commits":
        assert fields.keys() == {"message", "tree", "parents"}, "GitHub only signs a commit without an author"
        sha = digest([len(commits), fields])
        commits[sha] = {**fields, "author": BOT, "signed": True}
        return {"sha": sha}
    if match := re.fullmatch(r"(git/)?commits/(.*)", path):
        sha = refs.get(match[2], match[2])
        if sha not in commits:
            raise NotFound
        commit, tree = commits[sha], {"sha": commits[sha]["tree"]}
        return {
            "sha": sha,
            "tree": tree,
            "commit": {"tree": tree, "verification": {"verified": commit["signed"]}},
            "parents": [{"sha": parent} for parent in commit["parents"]],
            "author": {"login": commit["author"]},
        }
    if path == "pulls" and method == "GET":
        head = re.search(r"head=o:([^&]*)", query)[1]
        return [{"number": int(n)} for n, pull in pulls.items() if pull["head"] == head and pull["state"] == "open"]
    if path == "pulls":
        assert {fields["head"], fields["base"]} <= refs.keys()
        number = len(pulls) + 1
        pulls[str(number)] = {**fields, "state": "open", "merged": False}
        return {"number": number}
    if match := re.fullmatch(r"pulls/(\d+)", path):
        pulls[match[1]].update(fields)
        return {"merged": pulls[match[1]]["merged"]}
    if match := re.fullmatch(r"statuses/(.*)", path):
        state["statuses"][match[1]] = fields["state"]
        return {}
    if match := re.fullmatch(r"contents/(.*)", path):
        ref = query.removeprefix("ref=")
        if refs.get(ref, ref) not in commits:
            raise NotFound
        return trees[commits[refs.get(ref, ref)]["tree"]][match[1]][1]
    if path.startswith("actions/workflows/update.yml/runs"):
        return {"workflow_runs": state["runs"]}
    if match := re.fullmatch(r"actions/runs/(\d+)/jobs", path):
        return {"jobs": [{"name": name} for name in state["jobs"][match[1]]]}
    sys.exit(f"The stand-in for GitHub doesn't know {method} {path}")


def upstream(state, path):
    """What update.sh asks GitHub about llm-agents.nix, nixpkgs and treefmt-nix."""
    path, _, _ = path.partition("?")
    changes = state["agents"]
    revisions = [change["rev"] for change in changes]
    if match := re.fullmatch(rf"repos/{AGENTS}/commits/(.*)", path):
        change = next((change for change in changes if change["rev"] == match[1]), None)
        change = change or state["forks"].get(match[1])
        if change is None:
            raise NotFound
        date = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(NOW - change["age"] * HOUR))
        return {
            "commit": {
                "committer": {"name": change["by"], "date": date},
                "verification": {"verified": change["signed"]},
            }
        }
    if match := re.fullmatch(rf"repos/{AGENTS}/compare/(.*)\.\.\.main", path):
        if match[1] not in revisions:
            return {"status": "diverged"}
        return {"status": "identical" if match[1] == revisions[-1] else "ahead"}
    if path == f"repos/{AGENTS}/contents/flake.lock":
        return {"content": base64.b64encode(state["upstream"].encode()).decode()}
    if path.startswith("repos/nixos/nixpkgs/compare/"):
        return {"status": state["nixpkgs"]}
    if path.startswith("repos/numtide/treefmt-nix/compare/"):
        return {"status": state["treefmt"]}
    sys.exit(f"The stand-in for GitHub doesn't know GET {path}")


def gh(state, arguments):
    """`gh api`."""
    assert arguments.pop(0) == "api"
    method, path, fields, filter_, silent = None, None, {}, None, False
    while arguments:
        argument = arguments.pop(0)
        if argument == "-X":
            method = arguments.pop(0)
        elif argument in ("-f", "-F"):
            key, _, value = arguments.pop(0).partition("=")
            fields[key] = json.loads(value) if argument == "-F" else value
        elif argument == "--input":
            assert arguments.pop(0) == "-"
            fields = json.load(sys.stdin)
        elif argument == "--jq":
            filter_ = arguments.pop(0)
        elif argument == "-H":
            arguments.pop(0)
        elif argument == "--silent":
            silent = True
        else:
            assert path is None and not argument.startswith("-"), argument
            path = argument
    try:
        answer = github(state, method or ("POST" if fields else "GET"), path, fields)
    except NotFound:
        if not silent:
            print('{"message":"Not Found","status":"404"}')  # the real one puts this where the answer would be
        sys.exit("gh: Not Found (HTTP 404)")
    if silent:
        return
    if isinstance(answer, str):
        sys.stdout.write(answer)
    else:
        subprocess.run(["jq", "-r", filter_ or "."], input=json.dumps(answer), text=True, check=True)


def curl(state, arguments):
    """`curl -f` against GitHub's API, as update.sh uses it."""
    url = arguments[-1]
    assert url.startswith("https://api.github.com/"), url
    try:
        answer = upstream(state, url.removeprefix("https://api.github.com/"))
    except NotFound:
        sys.exit(22)
    sys.stdout.write(json.dumps(answer))


def git(state, arguments):
    """The branch heads of nixpkgs, and the history of claude-code on llm-agents.nix's main."""
    revisions = [change["rev"] for change in state["agents"]]
    if arguments[0] == "ls-remote":
        print(f"{'c' * 40}\t{arguments[-1]}")
    elif arguments[0] == "clone":
        Path(arguments[-1]).mkdir(parents=True)
    elif arguments[0] == "-C" and arguments[2] == "log":
        for change in reversed(state["agents"]):
            print(change["rev"], int(NOW - change["age"] * HOUR), change["by"])
    elif arguments[0] == "-C" and arguments[2:4] == ["merge-base", "--is-ancestor"]:
        older, newer = arguments[4:6]
        sys.exit(
            0 if older in revisions and newer in revisions and revisions.index(older) <= revisions.index(newer) else 1
        )
    else:
        sys.exit(f"The stand-in for git doesn't know {arguments}")


def node(lock, name):
    return lock["nodes"][lock["nodes"]["root"]["inputs"][name]]


class Repository:
    def __init__(self, source, changes=(), latest=BASE, lock_age=1):
        """`changes` are the claude-code changes on llm-agents.nix's main after main's, with their age in hours."""
        lock = json.loads((source / "flake.lock").read_text())
        node(lock, "nixpkgs")["locked"]["lastModified"] = NOW - lock_age * 24 * HOUR
        node(lock, "llm-agents")["locked"].update(
            {"rev": revision("old"), "narHash": nar_hash("old"), "lastModified": NOW - 1000 * HOUR}
        )
        self.lock = json.dumps(lock, indent=2) + "\n"
        own = {key: value for key, value in node(lock, "llm-agents")["inputs"].items() if isinstance(value, str)}
        nodes = {name: value for name, value in lock["nodes"].items() if name != "root"}
        theirs = {"nodes": {**nodes, "root": {"inputs": own}}, "root": "root", "version": 7}
        self.directory = Path(tempfile.mkdtemp())
        checkout = self.directory / "repository"
        (checkout / ".github").mkdir(parents=True)
        for script in [source / "update.sh", *(source / ".github").glob("*.sh")]:
            self.program(checkout / script.relative_to(source), script.read_text().partition("\n")[2])
        shutil.copy(source / ".github" / "lock.jq", checkout / ".github" / "lock.jq")
        programs = self.directory / "programs"
        programs.mkdir()
        for name in ("gh", "curl", "git"):
            self.program(programs / name, f'exec {sys.executable} -I {Path(__file__).resolve()} {name} "$@"')
        self.program(programs / "sleep", ":")
        files = {"flake.lock": self.lock, "package.nix": "the package"}
        old = {"rev": revision("old"), "age": 1000, "by": "GitHub", "signed": True}
        newer = [
            {"rev": revision(name), "age": age, "by": "GitHub", "signed": True}
            for name, age in sorted(changes, key=lambda change: -change[1])
        ]
        self.state = {
            "refs": {"main": BASE, **({"latest": latest} if latest else {})},
            "trees": {"tree": {name: ["100644", text] for name, text in files.items()}},
            "commits": {BASE: {"tree": "tree", "parents": [], "author": "someone", "signed": True}},
            "pulls": {},
            "statuses": {},
            "runs": [],
            "jobs": {},
            "agents": [old, *newer],
            "forks": {},
            "upstream": json.dumps(theirs),
            "nixpkgs": "ahead",
            "treefmt": "ahead",
        }

    @staticmethod
    def program(path, text):
        path.write_text(f"#!{shutil.which('bash')}\n{text}\n")
        path.chmod(0o755)

    def run(self, script, *arguments, **variables):
        state, output = self.directory / "state.json", self.directory / "output"
        state.write_text(json.dumps(self.state))
        output.write_text("")
        environment = {
            "PATH": f"{self.directory / 'programs'}:{os.environ['PATH']}",
            "HOME": str(self.directory),
            "STATE": str(state),
            "GITHUB_OUTPUT": str(output),
            "GITHUB_RUN_ID": "100",
            "RUNNER_TEMP": str(self.directory),
            "REPO": "o/r",
            "BASE": BASE,
            **variables,
        }
        files = self.state["trees"][self.state["commits"][environment["BASE"]]["tree"]]
        (self.directory / "repository" / "flake.lock").write_text(files["flake.lock"][1])
        command = ["bash", f".github/{script}.sh", *arguments]
        result = subprocess.run(
            command, cwd=self.directory / "repository", env=environment, capture_output=True, text=True
        )
        self.state = json.loads(state.read_text())
        outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
        return result.returncode, outputs, result.stdout + result.stderr

    def look(self, wanted=""):
        code, outputs, log = self.run("look", WANTED=wanted)
        assert code == 0, log
        return outputs.get("target"), outputs.get("version")

    def change(self, name):
        return next(change for change in self.state["agents"] if change["rev"] == revision(name))

    def agents_lock(self, name, lock=None):
        """main's flake.lock with llm-agents.nix at change `name`."""
        lock = json.loads(lock or self.lock)
        age = next((change["age"] for change in self.state["agents"] if change["rev"] == revision(name)), 0)
        locked = node(lock, "llm-agents")["locked"]
        locked.update({"rev": revision(name), "narHash": nar_hash(name), "lastModified": int(NOW - age * HOUR)})
        return json.dumps(lock, indent=2) + "\n"

    def propose(self, target="latest", text=None, title=None, files=None):
        if text is None:
            if target == "nixpkgs":
                text = next_lock(self.lock)
            else:
                waited = [change for change in self.state["agents"] if target == "latest" or change["age"] >= 72]
                text = self.agents_lock(next(name for name in NAMES if revision(name) == waited[-1]["rev"]))
        if title is None:
            title = "flake: update nixpkgs and treefmt-nix" if target == "nixpkgs" else "flake: update llm-agents"
        packed = {"flake.lock": text, **(files or {})}
        packed = {path: base64.b64encode(gzip.compress(content.encode())).decode() for path, content in packed.items()}
        return self.run("propose", TARGET=target, TITLE=title, BODY="why", FILES=json.dumps(packed))

    def land(self, outputs, result="success", target="latest"):
        number, sha = outputs["number"], outputs["sha"]
        return self.run("land", TARGET=target, RESULT=result, SHA=sha, PR=number, RUN="https://run")

    def commit(self, branch, parents=(BASE,), **files):
        """Somebody else's commit on a branch."""
        tree = {**self.state["trees"]["tree"], **{name: ["100644", text] for name, text in files.items()}}
        sha = digest([branch, files])
        self.state["trees"][sha] = tree
        self.state["commits"][sha] = {"tree": sha, "parents": [*parents], "author": "someone", "signed": True}
        self.state["refs"][branch] = sha
        return sha


NAMES = ["old", "one", "two", "three", "evil"]


def next_lock(lock, **changes):
    lock = json.loads(lock)
    locked = node(lock, "nixpkgs")["locked"]
    locked.update(
        {"rev": "c" * 40, "narHash": nar_hash("nixpkgs"), "lastModified": locked["lastModified"] + 1, **changes}
    )
    return json.dumps(lock, indent=2) + "\n"


def edited(lock, change):
    lock = json.loads(lock)
    change(lock)
    return json.dumps(lock, indent=2) + "\n"


def check(name, condition, log=""):
    if not condition:
        sys.exit(f"✗ {name}\n{log}")
    print(f"✓ {name}")


def test_wait(new):
    def has(changes, latest=None, **options):
        """A repository where latest has change `latest`."""
        repository = new(changes, **options)
        if latest:
            repository.commit("latest", **{"flake.lock": repository.agents_lock(latest)})
        return repository

    one, two = revision("one"), revision("two")
    check("nothing is due", has([]).look() == (None, None))
    check("latest gets a change at once", has([("one", 0)]).look() == ("latest", one))
    check("main doesn't", has([("one", 0)], "one").look() == (None, None))
    check("nor in its 72nd hour", has([("one", 71.9)], "one").look() == (None, None))
    check("it does after that", has([("one", 72.1)], "one").look() == ("llm-agents", one))
    newest = has([("one", 200), ("two", 90), ("three", 10)], "three")
    check("main gets the newest that has waited", newest.look() == ("llm-agents", two))
    check("but not one replaced within 6 hours", has([("one", 75), ("two", 70)], "two").look() == (None, None))
    check("it waits for the one that replaced it", has([("one", 85), ("two", 80)], "two").look() == ("llm-agents", two))
    check("one replaced 7 hours later is fine", has([("one", 75), ("two", 68)], "two").look() == ("llm-agents", one))
    repository = has([("one", 100)])
    repository.change("one")["by"] = "Somebody"
    check("a change that GitHub didn't merge doesn't count", repository.look() == (None, None))


def test_look(new):
    one = revision("one")

    def failed(*runs, **options):
        repository = new([("one", 1)], **options)
        repository.state["runs"] = [
            {"id": number, "status": "completed", "conclusion": "failure", "head_sha": head}
            for number, head in enumerate(runs, 1)
        ]
        names = ["look", f"update latest to {one}"]
        repository.state["jobs"] = {str(number): names for number in range(1, len(runs) + 1)}
        return repository

    check("latest comes before main", new([("one", 100)], lock_age=9).look()[0] == "latest")
    check("nixpkgs waits a week", new(lock_age=6).look()[0] is None and new(lock_age=8).look()[0] == "nixpkgs")
    check("latest is made if there's none", new(latest=None).look() == ("latest", revision("old")))
    repository = new()
    repository.commit("latest", **{"package.nix": "an older package"})
    check("latest catches up with main", repository.look() == ("latest", revision("old")))
    repository = new()
    repository.commit("latest", **{"flake.lock": next_lock(repository.lock)})
    check("and with main's lock", repository.look() == ("latest", revision("old")))

    check("one failure is tried again", failed(BASE).look()[0] == "latest")
    check("two failures wait", failed(BASE, BASE).look()[0] is None)
    check("nixpkgs doesn't wait for them", failed(BASE, BASE, lock_age=8).look()[0] == "nixpkgs")
    repository = failed(BASE, BASE)
    repository.state["agents"].append({"rev": revision("two"), "age": 0, "by": "GitHub", "signed": True})
    check("a newer change doesn't either", repository.look() == ("latest", revision("two")))
    check("nor do failures on an older main", failed("old", "old").look()[0] == "latest")
    check("nor does a run by hand", failed(BASE, BASE).look(wanted="latest")[0] == "latest")

    repository = new([("one", 1)])
    repository.state["runs"] = [{"id": 99, "status": "in_progress", "conclusion": None, "head_sha": BASE}]
    check("an earlier run goes first", repository.look()[0] is None)
    repository.state["runs"][0]["id"] = 101
    check("a later run doesn't", repository.look()[0] == "latest")
    repository.commit("main", **{"package.nix": "a newer package"})
    check("a run that main has left behind does nothing", repository.look()[0] is None)
    for target in ("latest", "llm-agents", "nixpkgs"):
        repository = new()
        repository.state["refs"][f"{target}-update/auto"] = BASE
        check(f"a leftover pull request for {target} is looked at", repository.look() == (target, "newest"))


def test_updates(new):
    repository = new([("one", 1)])
    before = repository.commit("latest", **{"package.nix": "an older package"})
    code, outputs, log = repository.propose()
    state = repository.state
    check("an update becomes a pull request", code == 0 and state["pulls"]["1"]["base"] == "latest", log)
    check("it's on top of both branches", state["commits"][outputs["sha"]]["parents"] == [BASE, before])
    _, again, _ = repository.propose()
    check("trying it again keeps its commit", again == outputs)
    check("and its pull request", [pull["state"] for pull in repository.state["pulls"].values()] == ["open"])
    code, _, log = repository.land(outputs)
    state = repository.state
    check("latest moves to the commit that was tested", state["refs"] == {"main": BASE, "latest": outputs["sha"]}, log)
    check("without losing what it had", code == 0 and before in ancestors(state["commits"], outputs["sha"]))
    check("its pull request is merged", state["pulls"]["1"]["merged"])
    check("its status is on the commit", state["statuses"] == {outputs["sha"]: "success"})
    check("then there's nothing to do", repository.look() == (None, None))
    code, outputs, log = repository.propose()
    check("proposing it once more does nothing", code == 0 and not outputs and len(state["pulls"]) == 1, log)

    repository.change("one")["age"] = 73
    check("main's turn comes", repository.look() == ("llm-agents", revision("one")))
    _, outputs, _ = repository.propose("llm-agents")
    code, _, log = repository.land(outputs, target="llm-agents")
    state = repository.state
    check("main moves to a commit of its own", code == 0 and state["refs"]["main"] == outputs["sha"], log)
    check("which leaves out latest's history", state["commits"][outputs["sha"]]["parents"] == [BASE])
    _, _, log = repository.run("look", WANTED="", BASE=outputs["sha"])
    check("and latest has nothing to catch up with", "Nothing to update" in log, log)

    repository = new([("one", 1)], latest=None)
    _, outputs, _ = repository.propose()
    code, _, log = repository.land(outputs)
    check("the first update makes latest", code == 0 and repository.state["refs"]["latest"] == outputs["sha"], log)

    repository = new()
    before = repository.commit("latest", **{"package.nix": "an older package"})
    code, outputs, log = repository.propose(title="")
    state = repository.state
    caught_up = state["commits"][state["refs"]["latest"]]
    check("latest catches up without an update", code == 0 and not outputs and caught_up["tree"] == "tree", log)
    check("which keeps its history too", caught_up["parents"] == [BASE, before] and not state["pulls"])

    for target, branch in (("latest", "latest"), ("llm-agents", "main")):
        repository = new([("one", 100)])
        _, outputs, _ = repository.propose(target)
        code, _, _ = repository.land(outputs, result="failure", target=target)
        still_open = repository.state["pulls"][outputs["number"]]["state"] == "open"
        check(f"a failed update of {branch} stays open", code == 1 and still_open)
        check(f"and {branch} stays as it is", repository.state["refs"][branch] == BASE)
        code, outputs, _ = repository.propose(target, title="")
        closed = all(pull["state"] == "closed" for pull in repository.state["pulls"].values())
        check("an unnecessary one is closed", code == 0 and not outputs and closed)

        repository = new([("one", 100)])
        _, outputs, _ = repository.propose(target)
        moved = repository.commit("main", **{"package.nix": "a newer package"})
        code, _, _ = repository.land(outputs, target=target)
        refs = repository.state["refs"]
        check("it waits if main moved", code == 0 and (refs["main"], refs["latest"]) == (moved, BASE))

    repository = new()
    code, outputs, log = repository.propose("nixpkgs")
    landed, _, more = repository.land(outputs, target="nixpkgs")
    check("a nixpkgs update lands on main", (code, landed) == (0, 0), log + more)
    check("with only its own change", repository.state["refs"] == {"main": outputs["sha"], "latest": BASE})


def test_attacks(new):
    lock = new().lock

    def refused(name, reason, target="latest", changes=(("one", 100),), setup=None, **proposal):
        repository = new(list(changes))
        if setup:
            setup(repository)
        code, outputs, log = repository.propose(target, **proposal)
        refs = repository.state["refs"]
        check(f"refused: {name}", code != 0 and not outputs and reason in log and len(refs) == 2, log)

    good = new([("one", 100)]).agents_lock("one")
    for target in ("latest", "llm-agents"):
        for name, reason, text in (
            ("a changed nixpkgs", "more than llm-agents", next_lock(good)),
            (
                "an older llm-agents",
                "newer revision",
                edited(good, lambda lock: node(lock, "llm-agents")["locked"].update(lastModified=1)),
            ),
            ("the same llm-agents", "newer revision", lock),
            (
                "llm-agents from somebody else",
                "newer revision",
                edited(good, lambda lock: node(lock, "llm-agents")["locked"].update(owner="evil")),
            ),
            (
                "llm-agents with a nixpkgs of its own",
                "follows ccvm's nixpkgs",
                edited(good, lambda lock: node(lock, "llm-agents")["inputs"].update(nixpkgs="nixpkgs")),
            ),
            (
                "its own inputs locked differently",
                "locks llm-agents.nix's own inputs differently",
                edited(good, lambda lock: lock["nodes"]["bun2nix"]["locked"].update(narHash=nar_hash("evil"))),
            ),
        ):
            refused(f"{name}, for {target}", reason, target, text=text)

        def unmerged(repository):
            repository.change("one")["by"] = "Somebody"

        def unsigned(repository):
            repository.change("one")["signed"] = False

        def fork(repository):
            repository.state["forks"][revision("evil")] = {"age": 100, "by": "GitHub", "signed": True}

        refused(
            f"a change GitHub didn't merge, for {target}", "didn't merge and sign", target, setup=unmerged, text=good
        )
        refused(
            f"a change GitHub didn't sign, for {target}", "didn't merge and sign", target, setup=unsigned, text=good
        )
        evil = new([("one", 100)]).agents_lock("evil")
        refused(
            f"a commit from a fork of llm-agents.nix, for {target}",
            "isn't on its main branch",
            target,
            setup=fork,
            text=evil,
        )
    refused(
        "main skipping the wait",
        "less than 72 hours",
        "llm-agents",
        (("one", 71),),
        text=new([("one", 71)]).agents_lock("one"),
    )
    repository = new([("one", 1)])
    code, outputs, log = repository.propose("latest")
    check("latest doesn't wait", code == 0 and outputs, log)

    for name, reason, text in (
        ("nixpkgs from somebody else", "more than the revisions", next_lock(lock).replace('"nixos"', '"evil"')),
        ("an older nixpkgs", "aren't at newer revisions", next_lock(lock, lastModified=1)),
        ("something that isn't a revision", "aren't at newer revisions", next_lock(lock, rev="main")),
        ("a changed llm-agents", "more than the revisions", new([("one", 100)]).agents_lock("one", next_lock(lock))),
    ):
        refused(name, reason, "nixpkgs", text=text)

    def nixpkgs_fork(repository):
        repository.state["nixpkgs"] = "diverged"

    refused("a commit from a fork of nixpkgs", "isn't on nixos/nixpkgs", "nixpkgs", setup=nixpkgs_fork)
    refused("a title that isn't an update's", "isn't the title", title="an update\n\nCo-authored-by: Evil <e@v.il>")
    refused("another file handed over", "no business changing", files={".github/workflows/e.yml": "evil"})

    def tampered(name, target, reason, files=None, setup=None, **changes):
        repository = new([("one", 100), ("two", 10)])
        repository.commit("latest", **{"package.nix": "an older package"})
        _, outputs, _ = repository.propose(target)
        commit = repository.state["commits"][outputs["sha"]]
        if files:
            repository.state["trees"]["evil"] = {**repository.state["trees"][commit["tree"]], **files}
            commit["tree"] = "evil"
        commit.update(changes)
        if setup:
            setup(repository)
        refs = {**repository.state["refs"]}
        code, _, log = repository.land(outputs, target=target)
        stayed = all(repository.state["refs"][branch] == refs[branch] for branch in ("main", "latest"))
        check(f"not landed on {target}: {name}", code != 0 and stayed and reason in log, log)

    for target in ("latest", "llm-agents"):
        swapped = next_lock(new([("one", 100)]).agents_lock("one"))
        for name, reason, files in (
            ("a commit that changes another file", "changes other files", {"package.nix": ["100644", "evil"]}),
            ("a commit that adds a file", "changes other files", {".github/workflows/e.yml": ["100644", "evil"]}),
            ("flake.lock as a link", "changes other files", {"flake.lock": ["120000", "flake.lock"]}),
            ("a lock swapped after the proposal", "guard refuses", {"flake.lock": ["100644", swapped]}),
        ):
            tampered(name, target, reason, files)
        tampered("somebody else's commit", target, "somebody else made it", author="evil")
        tampered("a commit GitHub didn't sign", target, "did not sign it", signed=False)
        tampered("a commit on top of something else", target, "on top of what is there", parents=[BASE, BASE])

        def withdrawn(repository):
            repository.state["agents"] = [
                change for change in repository.state["agents"] if change["rev"] != revision("one")
            ]

        if target == "llm-agents":
            tampered("a change llm-agents.nix withdrew during the checks", target, "guard refuses", setup=withdrawn)
    too_early = new([("two", 10)]).agents_lock("two")
    tampered("a change that's too new", "llm-agents", "less than 72 hours", {"flake.lock": ["100644", too_early]})


if sys.argv[1] in ("gh", "curl", "git"):
    state_file = Path(os.environ["STATE"])
    state = json.loads(state_file.read_text())
    {"gh": gh, "curl": curl, "git": git}[sys.argv[1]](state, sys.argv[2:])
    state_file.write_text(json.dumps(state))
else:
    source = Path(sys.argv[1])
    for test in (test_wait, test_look, test_updates, test_attacks):
        test(lambda *arguments, **options: Repository(source, *arguments, **options))
