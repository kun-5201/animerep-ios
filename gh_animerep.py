#!/usr/bin/env python3
"""GitHub API client for kun-5201/animerep-ios (Animerep app).
Adapted from ~/workspace/quhaotui-ios/gh_qu.py (same auth pattern).

The PAT never appears in this file, in arguments, in env vars or in logs.
Every request goes through dynamic_credentials.add_surrogate_to_request,
which places a surrogate that authd swaps for the real token only on
approved requests to api.github.com.

Usage:
  gh_qu.py create              # POST /user/repos -> kun-5201/animerep-ios
  gh_qu.py verify              # GET /user + GET repo + GET main head
  gh_qu.py push_all [--message "msg"]
                                # upload every project file (except the
                                # exclusions below) as one commit on main.
                                # First push creates the repo root commit;
                                # later pushes build on the remote head.
  gh_qu.py push [--message "msg"] repo/path=/local/path ...
                                # upload blobs ONLY for the listed files
  gh_qu.py runs                # list recent workflow runs
  gh_qu.py run <id>            # GET one workflow run
  gh_qu.py jobs <run_id>       # list jobs of a run
  gh_qu.py artifacts <run_id>  # list artifacts of a run
  gh_qu.py dispatch            # trigger build-unsigned-ipa.yml
                                # (workflow_dispatch) on main
  gh_qu.py download <run_id> <out_zip>
                                # download the animerep-ipa artifact zip
"""
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.request

sys.path.insert(0, "/opt/muse/skills/custom-connector-setup/bin")
from dynamic_credentials import add_surrogate_to_request

API = "https://api.github.com"
OWNER = "kun-5201"
REPO = "animerep-ios"
BRANCH = "main"
WORKFLOW = "build-unsigned-ipa.yml"
PROJECT_DIR = os.path.dirname(os.path.abspath(__file__))
DEFAULT_MESSAGE = "动漫共和国 v1.0.0：animerep.com 原生客户端（首页/搜索/详情/播放/邮箱登录/观看历史/液态玻璃）"

# push_all exclusions: CI-generated, build products, this helper itself.
# Pods/ 不推（~233MB，CI 里 pod install 现装；Podfile 与 Podfile.lock 要推，
# 锁版本用）。dist/animerep.ipa 是交付物，另走 targeted push（[skip ci]）。
EXCLUDE_NAMES = {"gh_qu.py", "BuildInfo.generated.swift"}
EXCLUDE_SUFFIXES = (".xcodeproj",)
EXCLUDE_DIRS = {".git", "__pycache__", "Pods"}


def gh(method, path, body=None, expect=(200, 201)):
    url = API + path
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("X-GitHub-Api-Version", "2022-11-28")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    add_surrogate_to_request(req, "custom.github", allowed_hosts=["api.github.com"])
    try:
        with urllib.request.build_opener().open(req, timeout=60) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8") or "{}")
    except urllib.error.HTTPError as e:
        text = e.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"{method} {path} -> HTTP {e.code}: {text[:500]}")


def gh_status(method, path, body=None):
    """Like gh() but returns (status, data) instead of raising on HTTP error."""
    url = API + path
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("X-GitHub-Api-Version", "2022-11-28")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    add_surrogate_to_request(req, "custom.github", allowed_hosts=["api.github.com"])
    try:
        with urllib.request.build_opener().open(req, timeout=60) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8") or "{}")
    except urllib.error.HTTPError as e:
        text = e.read().decode("utf-8", errors="replace")
        try:
            return e.code, json.loads(text or "{}")
        except json.JSONDecodeError:
            return e.code, {"message": text[:500]}


def seed():
    """Create the root commit via the Contents API (the git/blobs endpoint
    returns 409 'Git Repository is empty' until the repo has one commit).
    Seeds README.md, then push_all can build on the main head."""
    with open(os.path.join(PROJECT_DIR, "README.md"), "rb") as f:
        content = base64.b64encode(f.read()).decode("ascii")
    status, data = gh_status("PUT", f"/repos/{OWNER}/{REPO}/contents/README.md",
                             {"message": "seed: initial commit", "content": content})
    if status in (200, 201):
        print(f"seeded README.md: {data.get('commit', {}).get('sha')}")
    else:
        raise RuntimeError(f"seed failed: HTTP {status}: {json.dumps(data)[:500]}")


def create():
    status, data = gh_status("POST", "/user/repos", {
        "name": REPO,
        "private": False,
        "description": "动漫共和国 animerep.com 第三方 iOS 客户端（SwiftUI 原生 App，未签名 IPA 供侧载）",
        "auto_init": False,
    })
    if status in (200, 201):
        print(f"repo created: {data.get('full_name')} (HTTP {status})")
    elif status == 422:
        print(f"repo already exists (HTTP 422): {data.get('message')}")
    else:
        raise RuntimeError(f"create failed: HTTP {status}: {json.dumps(data)[:500]}")
    for attempt in range(30):
        status, repo = gh_status("GET", f"/repos/{OWNER}/{REPO}")
        if status == 200:
            print(f"repo ready: {repo.get('full_name')} default={repo.get('default_branch')} private={repo.get('private')}")
            return
        print(f"  poll {attempt + 1}: GET repo -> HTTP {status}, waiting 5s")
        time.sleep(5)
    raise RuntimeError("repo did not become ready after 30 polls")


def verify():
    status, me = gh("GET", "/user")
    print(f"user: {me.get('login')} (HTTP {status})")
    status, repo = gh("GET", f"/repos/{OWNER}/{REPO}")
    print(f"repo: {repo.get('full_name')} default={repo.get('default_branch')} private={repo.get('private')}")
    status, ref = gh("GET", f"/repos/{OWNER}/{REPO}/git/ref/heads/{BRANCH}")
    print(f"{BRANCH} head: {ref['object']['sha']}")


def remote_head():
    _, ref = gh("GET", f"/repos/{OWNER}/{REPO}/git/ref/heads/{BRANCH}")
    return ref["object"]["sha"]


def upload_blobs(files):
    """files: list of (repo_path, local_path). Returns tree entries."""
    tree_entries = []
    for repo_path, local_path in files:
        with open(local_path, "rb") as f:
            content = base64.b64encode(f.read()).decode("ascii")
        for attempt in range(3):
            try:
                _, blob = gh("POST", f"/repos/{OWNER}/{REPO}/git/blobs",
                             {"content": content, "encoding": "base64"})
                break
            except RuntimeError as e:
                if attempt == 2:
                    raise
                print(f"  retry blob {repo_path}: {e}")
                time.sleep(2)
        tree_entries.append({"path": repo_path, "mode": "100644",
                             "type": "blob", "sha": blob["sha"]})
        print(f"  blob {repo_path}: {blob['sha']}")
    return tree_entries


def commit_tree(tree_entries, message):
    """Create a commit on main. Handles both empty-repo (no head yet)
    and normal (head exists) cases."""
    status, _ = gh_status("GET", f"/repos/{OWNER}/{REPO}/git/ref/heads/{BRANCH}")
    if status == 404:
        print("no main ref yet: creating root commit")
        _, tree = gh("POST", f"/repos/{OWNER}/{REPO}/git/trees",
                     {"tree": tree_entries})
        print(f"tree: {tree['sha']}")
        _, commit = gh("POST", f"/repos/{OWNER}/{REPO}/git/commits",
                       {"message": message, "tree": tree["sha"], "parents": []})
        print(f"commit: {commit['sha']}")
        _, ref = gh("POST", f"/repos/{OWNER}/{REPO}/git/refs",
                    {"ref": f"refs/heads/{BRANCH}", "sha": commit["sha"]})
        print(f"{BRANCH} now at: {ref['object']['sha']}")
    else:
        head_sha = remote_head()
        _, head_commit = gh("GET", f"/repos/{OWNER}/{REPO}/git/commits/{head_sha}")
        base_tree = head_commit["tree"]["sha"]
        print(f"{BRANCH} head: {head_sha} base_tree: {base_tree}")
        _, tree = gh("POST", f"/repos/{OWNER}/{REPO}/git/trees",
                     {"base_tree": base_tree, "tree": tree_entries})
        print(f"tree: {tree['sha']}")
        _, commit = gh("POST", f"/repos/{OWNER}/{REPO}/git/commits",
                       {"message": message, "tree": tree["sha"], "parents": [head_sha]})
        print(f"commit: {commit['sha']}")
        _, ref = gh("PATCH", f"/repos/{OWNER}/{REPO}/git/refs/heads/{BRANCH}",
                    {"sha": commit["sha"], "force": False})
        print(f"{BRANCH} now at: {ref['object']['sha']}")
    print(f"https://github.com/{OWNER}/{REPO}/commit/{commit['sha']}")
    return commit["sha"]


def collect_project_files():
    files = []
    for root, dirs, names in os.walk(PROJECT_DIR):
        dirs[:] = [d for d in dirs if d not in EXCLUDE_DIRS]
        for name in sorted(names):
            if name in EXCLUDE_NAMES:
                continue
            if name.endswith(EXCLUDE_SUFFIXES):
                continue
            local = os.path.join(root, name)
            rel = os.path.relpath(local, PROJECT_DIR).replace(os.sep, "/")
            files.append((rel, local))
    return files


def push_all(argv):
    message = DEFAULT_MESSAGE
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--message":
            i += 1
            if i >= len(argv):
                raise SystemExit("push_all: --message needs a value")
            message = argv[i]
        else:
            raise SystemExit(f"push_all: bad argument {a!r}")
        i += 1
    files = collect_project_files()
    print(f"files: {len(files)}")
    for rp, lp in files:
        print(f"  {rp} <- {lp}")
    entries = upload_blobs(files)
    print(f"blobs done: {len(entries)}")
    commit_tree(entries, message)


def push(argv):
    message = DEFAULT_MESSAGE
    pairs = []
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--message":
            i += 1
            if i >= len(argv):
                raise SystemExit("push: --message needs a value")
            message = argv[i]
        elif "=" in a:
            pairs.append(a)
        else:
            raise SystemExit(f"push: bad argument {a!r}; expected repo/path=/local/path")
        i += 1
    if not pairs:
        raise SystemExit("push: no files given; usage: push [--message \"msg\"] repo/path=/local/path ...")
    files = []
    for pair in pairs:
        repo_path, local_path = pair.split("=", 1)
        if not repo_path:
            raise SystemExit(f"push: bad file spec {pair!r}")
        files.append((repo_path, local_path))
    print(f"files: {len(files)}")
    for rp, lp in files:
        print(f"  {rp} <- {lp}")
    entries = []
    for repo_path, local_path in files:
        if not local_path:
            entries.append({"path": repo_path, "mode": "100644",
                            "type": "blob", "sha": None})
            print(f"  delete {repo_path}")
            continue
        entries.extend(upload_blobs([(repo_path, local_path)]))
    print(f"blobs done: {len(entries)}")
    commit_tree(entries, message)


def dispatch():
    _, data = gh("POST", f"/repos/{OWNER}/{REPO}/actions/workflows/{WORKFLOW}/dispatches",
                 {"ref": BRANCH})
    print(f"dispatched {WORKFLOW} on {BRANCH}: {data}")


def runs():
    _, data = gh("GET", f"/repos/{OWNER}/{REPO}/actions/runs?per_page=5&branch={BRANCH}")
    for r in data.get("workflow_runs", []):
        print(r["id"], r["name"], r["head_sha"][:7], r["status"], r.get("conclusion"),
              r["html_url"])


def tree(sha):
    _, data = gh("GET", f"/repos/{OWNER}/{REPO}/git/trees/{sha}?recursive=1")
    print(f"tree {sha} truncated={data.get('truncated')}")
    for e in data.get("tree", []):
        print(e["type"], e["path"])


def run(run_id):
    _, data = gh("GET", f"/repos/{OWNER}/{REPO}/actions/runs/{run_id}")
    print(json.dumps(data, indent=2)[:4000])


def jobs(run_id):
    _, data = gh("GET", f"/repos/{OWNER}/{REPO}/actions/runs/{run_id}/jobs")
    for j in data.get("jobs", []):
        print(j["id"], j["name"], j["status"], j.get("conclusion"),
              j.get("started_at"), j.get("completed_at"))
        for s in j.get("steps", []):
            print(f"   {s['number']}. {s['name']}: {s['status']} {s.get('conclusion')}")


def artifacts(run_id):
    _, data = gh("GET", f"/repos/{OWNER}/{REPO}/actions/runs/{run_id}/artifacts")
    print(f"total_count: {data.get('total_count')}")
    for a in data.get("artifacts", []):
        print(a["id"], a["name"], a["size_in_bytes"], "expired" if a.get("expired") else "live",
              a["archive_download_url"])


def download(run_id, out_path):
    """Download the animerep-ipa artifact zip for a run.
    The surrogate auth must NOT follow the 302 redirect: request the
    archive_download_url with auth, read the Location header, then fetch
    that URL directly without auth."""
    _, data = gh("GET", f"/repos/{OWNER}/{REPO}/actions/runs/{run_id}/artifacts")
    arts = [a for a in data.get("artifacts", [])
            if not a.get("expired") and a.get("name") == "animerep-ipa"]
    if not arts:
        arts = [a for a in data.get("artifacts", []) if not a.get("expired")]
    if not arts:
        raise SystemExit("no live artifacts")
    art = arts[0]
    print("artifact:", art["id"], art["name"], art["size_in_bytes"])

    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            return None

    req2 = urllib.request.Request(art["archive_download_url"])
    req2.add_header("Accept", "application/vnd.github+json")
    add_surrogate_to_request(req2, "custom.github", allowed_hosts=["api.github.com"])
    opener = urllib.request.build_opener(NoRedirect)
    try:
        with opener.open(req2) as r:
            raise SystemExit(f"expected 302, got {r.status}")
    except urllib.error.HTTPError as e:
        if e.code not in (301, 302):
            raise
        loc = e.headers["Location"]
    print("redirect to:", loc[:120], "...")
    req3 = urllib.request.Request(loc)
    with urllib.request.urlopen(req3) as r, open(out_path, "wb") as f:
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk)
    print("saved:", out_path)


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "verify"
    if cmd == "create":
        create()
    elif cmd == "seed":
        seed()
    elif cmd == "push_all":
        push_all(sys.argv[2:])
    elif cmd == "push":
        push(sys.argv[2:])
    elif cmd == "tree":
        tree(sys.argv[2])
    elif cmd == "run":
        run(sys.argv[2])
    elif cmd == "jobs":
        jobs(sys.argv[2])
    elif cmd == "artifacts":
        artifacts(sys.argv[2])
    elif cmd == "download":
        download(sys.argv[2], sys.argv[3])
    elif cmd in ("verify", "runs", "dispatch"):
        {"verify": verify, "runs": runs, "dispatch": dispatch}[cmd]()
    else:
        raise SystemExit(f"unknown command: {cmd}")
