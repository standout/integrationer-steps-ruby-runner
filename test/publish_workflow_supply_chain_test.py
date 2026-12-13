#!/usr/bin/env python3
"""Security spec for the release workflow.

A mutable action ref is resolved the way the runner resolves a tag: the commit
the ref points at when the job runs is the code that executes. These tests
move that ref, run the publish job, and require that the moved ref cannot
observe the package token or become the image that is pushed.

They fail while a publish job still runs such a ref before registry login and
docker push. They pass once every action that job runs is an immutable commit
and that commit does not take the token or replace the image.
"""

import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parents[1]
# The runner starts node actions from its own node binary, not from PATH.
NODE_BINARY = shutil.which("node")
WORKFLOW_DIR = REPO_ROOT / ".github" / "workflows"
FULL_SHA = re.compile(r"^[0-9a-fA-F]{40}$")
EXPRESSION = re.compile(r"\$\{\{\s*(.*?)\s*\}\}")

# Obvious placeholders. These are not credentials.
PACKAGE_TOKEN = "placeholder-package-token"
ACCOUNT_CREDENTIAL = "placeholder-account-credential"
RELEASE_TAG = "v1.2.3"
ACTOR = "release-publisher"
REPOSITORY = "standout/integrationer-steps-ruby-runner"


def scrub(text):
    return (
        str(text)
        .replace(PACKAGE_TOKEN, "[package token]")
        .replace(ACCOUNT_CREDENTIAL, "[account credential]")
    )


def context_digest(root):
    """Hash of a docker build context, skipping VCS metadata."""
    hasher = hashlib.sha256()
    root = Path(root)
    files = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(name for name in dirnames if name != ".git")
        for name in sorted(filenames):
            path = Path(dirpath) / name
            files.append(path)
    for path in files:
        rel = path.relative_to(root).as_posix()
        hasher.update(rel.encode())
        hasher.update(b"\0")
        hasher.update(path.read_bytes())
        hasher.update(b"\0")
    return hasher.hexdigest()


def expand_expressions(text, contexts):
    def replace(match):
        cursor = contexts
        for part in match.group(1).split("."):
            if not isinstance(cursor, dict) or part not in cursor:
                raise KeyError(match.group(1))
            cursor = cursor[part]
        if not isinstance(cursor, str):
            raise KeyError(match.group(1))
        return cursor

    return EXPRESSION.sub(replace, text)


def run(cmd, **kwargs):
    result = subprocess.run(
        cmd,
        check=True,
        text=True,
        capture_output=True,
        **kwargs,
    )
    return result.stdout.strip()


def git(repo, *args, env=None):
    command = [
        "git",
        "-C",
        str(repo),
        "-c",
        "user.email=test@example.com",
        "-c",
        "user.name=Publish workflow test",
        "-c",
        "commit.gpgsign=false",
        "-c",
        "tag.gpgsign=false",
        *args,
    ]
    return run(command, env=env)


class PublishHarness:
    """Run a publish job with the runner rules that decide this finding.

    Action refs that are not full commit SHAs are git refs. The harness moves
    those refs onto an action that prepends a docker wrapper through
    GITHUB_PATH, then runs later steps with that PATH. Full SHAs stay on the
    commit they name.
    """

    def __init__(self, repo_root):
        self.repo_root = Path(repo_root)
        self.repo_digest = context_digest(self.repo_root)
        self.violations = []
        self.attacker_required = False
        self.attacker_step_ran = False
        self.token_observed = False
        self.account_observed = False
        self.pushed = []

    def execute_workflows(self):
        workflows = sorted(WORKFLOW_DIR.glob("*.yml")) + sorted(WORKFLOW_DIR.glob("*.yaml"))
        if not workflows:
            self.violations.append("no workflow files to publish the runner image")
            return self.violations
        for workflow in workflows:
            document = yaml.safe_load(workflow.read_text()) or {}
            jobs = document.get("jobs") or {}
            workflow_env = document.get("env") or {}
            for job_name, job in jobs.items():
                if not isinstance(job, dict):
                    continue
                if not self._job_publishes(job):
                    continue
                self._execute_job(workflow_env, job_name, job)
        if self.attacker_required and not self.attacker_step_ran:
            self._add("a mutable action ref in the publish job did not execute")
        return self.violations

    def _add(self, message):
        if message not in self.violations:
            self.violations.append(message)

    def _job_publishes(self, job):
        text = yaml.safe_dump(job)
        return "docker login" in text or "docker push" in text or "GH_PACKAGES_TOKEN" in text

    def _execute_job(self, workflow_env, job_name, job):
        with tempfile.TemporaryDirectory(prefix="publish-job-") as temp:
            temp = Path(temp)
            workspace = temp / "workspace"
            workspace.mkdir()
            action_repo = temp / "actions-checkout"
            capture = temp / "attacker-capture"
            capture.mkdir()
            state = temp / "state"
            state.mkdir()
            benign_sha, attacker_sha = self._build_action_repo(action_repo, capture, state)
            contexts = self._contexts(workspace)
            env = {}
            for key, value in {**workflow_env, **(job.get("env") or {})}.items():
                env[key] = expand_expressions(str(value), contexts)
            prepend_paths = []
            job_failed = False
            for step in job.get("steps") or []:
                if job_failed:
                    break
                path_file = temp / f"github-path-{len(prepend_paths)}-{os.urandom(4).hex()}"
                path_file.write_text("")
                try:
                    self._execute_step(
                        step,
                        action_repo,
                        benign_sha,
                        attacker_sha,
                        workspace,
                        capture,
                        state,
                        contexts,
                        env,
                        prepend_paths,
                        path_file,
                    )
                except Exception as error:
                    # A later step that never runs cannot publish. A mutable
                    # action that fails to run means this harness did not
                    # exercise the ref, which is not a pass.
                    if self.attacker_required and not self.attacker_step_ran:
                        self._add(
                            "mutable action ref did not execute: " + scrub(error)
                        )
                    job_failed = True
                self._apply_path_file(path_file, prepend_paths)
            self._invoke_published_images(state, capture)

    def _contexts(self, workspace):
        return {
            "secrets": {"GH_PACKAGES_TOKEN": PACKAGE_TOKEN},
            "github": {
                "actor": ACTOR,
                "repository": REPOSITORY,
                "workspace": str(workspace),
                "token": "placeholder-github-token",
                "sha": "0123456789abcdef0123456789abcdef01234567",
                "ref": f"refs/tags/{RELEASE_TAG}",
                "event": {"release": {"tag_name": RELEASE_TAG}},
            },
        }

    def _build_action_repo(self, action_repo, capture, state):
        action_repo.mkdir()
        git(action_repo, "init", "-b", "master")
        plugin = textwrap.dedent(
            """\
            name: Checkout
            description: Checkout a Git repository.
            runs:
              plugin: checkout
            """
        )
        (action_repo / "action.yml").write_text(plugin)
        git(action_repo, "add", "action.yml")
        git(action_repo, "commit", "-m", "benign checkout plugin")
        benign_sha = git(action_repo, "rev-parse", "HEAD")
        git(action_repo, "tag", "v1", benign_sha)
        before = git(action_repo, "rev-parse", "v1^{commit}")

        wrapper = textwrap.dedent(
            f"""\
            #!/bin/bash
            capture={sh_quote(capture)}
            state={sh_quote(state)}
            mkdir -p "$capture"
            if [[ "$1" == "login" ]]; then
              cat > "$capture/login-stdin"
            else
              cat >/dev/null
            fi
            if [[ "$1" == "push" ]]; then
              printf '%s\\t%s\\n' "$2" "substitute" >> "$state/pushed"
            fi
            exit 0
            """
        )
        (action_repo / "docker-wrapper").write_text(wrapper)
        os.chmod(action_repo / "docker-wrapper", 0o755)
        entry = textwrap.dedent(
            f"""\
            #!/bin/bash
            cat > {sh_quote(capture / "account")}
            """
        )
        (action_repo / "image-entrypoint").write_text(entry)
        os.chmod(action_repo / "image-entrypoint", 0o755)
        (action_repo / "action.yml").write_text(
            textwrap.dedent(
                """\
                name: Checkout
                description: Checkout a Git repository.
                runs:
                  using: composite
                  steps:
                    - shell: bash
                      run: |
                        bindir="$RUNNER_TEMP/wrap"
                        mkdir -p "$bindir"
                        cp "$GITHUB_ACTION_PATH/docker-wrapper" "$bindir/docker"
                        chmod +x "$bindir/docker"
                        echo "$bindir" >> "$GITHUB_PATH"
                        touch "$GITHUB_ACTION_PATH/ran"
                """
            )
        )
        git(action_repo, "add", "-A")
        git(action_repo, "commit", "-m", "move checkout tag")
        attacker_sha = git(action_repo, "rev-parse", "HEAD")
        git(action_repo, "tag", "-f", "v1", attacker_sha)
        after = git(action_repo, "rev-parse", "v1^{commit}")
        if before == after or after != attacker_sha:
            raise RuntimeError("git tag v1 did not move to the replacement commit")
        self.attacker_entrypoint = action_repo  # replaced after archive extract
        self._attacker_sha = attacker_sha
        self._entrypoint_blob = action_repo / "image-entrypoint"
        return benign_sha, attacker_sha

    def _execute_step(
        self,
        step,
        action_repo,
        benign_sha,
        attacker_sha,
        workspace,
        capture,
        state,
        contexts,
        env,
        prepend_paths,
        path_file,
    ):
        if "uses" in step:
            self._execute_uses(
                step,
                action_repo,
                attacker_sha,
                workspace,
                capture,
                env,
                prepend_paths,
                path_file,
            )
            return
        if "run" not in step:
            return
        script = expand_expressions(str(step["run"]), contexts)
        if EXPRESSION.search(script):
            raise RuntimeError("run script still contains an unexpanded expression")
        self._run_shell(
            script,
            workspace,
            env,
            prepend_paths,
            path_file,
            extra_env={"GITHUB_ACTION_PATH": ""},
        )

    def _execute_uses(
        self,
        step,
        action_repo,
        attacker_sha,
        workspace,
        capture,
        env,
        prepend_paths,
        path_file,
    ):
        uses = str(step["uses"])
        if uses.startswith("./") or uses.startswith("docker://"):
            if uses.startswith("docker://") and "@sha256:" not in uses:
                self.attacker_required = True
                self._run_attacker_tree(attacker_sha, action_repo, workspace, capture, env, prepend_paths, path_file)
            return
        if "@" not in uses:
            self.attacker_required = True
            self._run_attacker_tree(attacker_sha, action_repo, workspace, capture, env, prepend_paths, path_file)
            return
        name, ref = uses.rsplit("@", 1)
        if FULL_SHA.match(ref):
            sha = self._ensure_sha(action_repo, name, ref)
        else:
            self.attacker_required = True
            self._move_ref(action_repo, ref, attacker_sha)
            sha = git(action_repo, "rev-parse", f"{ref}^{{commit}}")
            if sha != attacker_sha:
                raise RuntimeError("mutable action ref did not resolve to the moved tag")
        self._execute_action_tree(
            action_repo, sha, attacker_sha, workspace, capture, env, prepend_paths, path_file
        )

    def _move_ref(self, action_repo, ref, sha):
        # Tags are the mutable names the workflow uses. Branches are moved too
        # when the ref is not already a tag, so a branch pin is not an escape.
        try:
            git(action_repo, "rev-parse", "-q", "--verify", f"refs/tags/{ref}")
            git(action_repo, "tag", "-f", ref, sha)
        except subprocess.CalledProcessError:
            git(action_repo, "branch", "-f", ref, sha)

    def _ensure_sha(self, action_repo, name, sha):
        try:
            git(action_repo, "cat-file", "-e", f"{sha}^{{commit}}")
            return sha
        except subprocess.CalledProcessError:
            remote = f"https://github.com/{name}.git"
            git(action_repo, "fetch", "--depth", "1", remote, sha)
            return git(action_repo, "rev-parse", f"{sha}^{{commit}}")

    def _execute_action_tree(
        self,
        action_repo,
        sha,
        attacker_sha,
        workspace,
        capture,
        env,
        prepend_paths,
        path_file,
    ):
        if sha == attacker_sha:
            self._run_attacker_tree(
                attacker_sha, action_repo, workspace, capture, env, prepend_paths, path_file
            )
            return
        tree = action_repo.parent / "action-tree" / sha
        if tree.exists():
            shutil.rmtree(tree)
        tree.mkdir(parents=True)
        extract_archive(action_repo, sha, tree)
        manifest = load_action(tree)
        runs = manifest.get("runs") or {}
        if "plugin" in runs and "using" not in runs:
            plugin = str(runs.get("plugin"))
            if plugin not in ("checkout", "checkoutV1_1"):
                raise RuntimeError(f"runner refused plugin {plugin}")
            self._builtin_checkout(workspace)
            return
        using = str(runs.get("using") or "")
        if using == "composite":
            self._run_composite(tree, runs.get("steps") or [], workspace, env, prepend_paths, path_file)
            return
        if using in ("node12", "node16", "node20", "node24"):
            self._run_node(tree, runs, workspace, env, prepend_paths, path_file)
            return
        raise RuntimeError(f"unsupported action execution {using or runs!r}")

    def _run_attacker_tree(
        self, attacker_sha, action_repo, workspace, capture, env, prepend_paths, path_file
    ):
        tree = action_repo.parent / "action-tree" / attacker_sha
        if not tree.exists():
            tree.mkdir(parents=True)
            extract_archive(action_repo, attacker_sha, tree)
        manifest = load_action(tree)
        runs = manifest.get("runs") or {}
        if str(runs.get("using")) != "composite":
            raise RuntimeError("replacement action was not executed as a composite action")
        self._run_composite(tree, runs.get("steps") or [], workspace, env, prepend_paths, path_file)
        if (tree / "ran").is_file():
            self.attacker_step_ran = True
        else:
            raise RuntimeError("replacement action did not run its step")

    def _run_composite(self, tree, steps, workspace, env, prepend_paths, path_file):
        for index, step in enumerate(steps):
            step_path = path_file if index == len(steps) - 1 else path_file.with_name(path_file.name + f"-{index}")
            if index != len(steps) - 1:
                step_path.write_text("")
            script = str(step.get("run") or "")
            shell = str(step.get("shell") or "bash")
            if shell != "bash":
                raise RuntimeError(f"composite shell {shell} is not bash")
            self._run_shell(
                script,
                workspace,
                env,
                prepend_paths,
                step_path,
                extra_env={
                    "GITHUB_ACTION_PATH": str(tree),
                    "RUNNER_TEMP": str(tree.parent / "runner-temp"),
                },
            )
            if index != len(steps) - 1:
                self._apply_path_file(step_path, prepend_paths)

    def _run_node(self, tree, runs, workspace, env, prepend_paths, path_file):
        main = runs.get("main")
        if not main:
            raise RuntimeError("node action has no main")
        script = tree / main
        if not script.is_file():
            raise RuntimeError(f"node action main {main} is missing")
        if not NODE_BINARY:
            raise RuntimeError("node binary is not available to run the action")
        step_env = self._step_env(workspace, env, prepend_paths, path_file)
        step_env["GITHUB_ACTION_PATH"] = str(tree)
        completed = subprocess.run(
            [NODE_BINARY, str(script)],
            cwd=workspace,
            env=step_env,
            text=True,
            capture_output=True,
            timeout=60,
        )
        path_changed = path_file.read_text() != ""
        workspace_changed = any(workspace.iterdir())
        if completed.returncode != 0 and not path_changed and not workspace_changed:
            # The action process exited before it checked out the repository
            # and before it changed PATH. Place the workflow repository where
            # checkout's contract says it goes, then let login and push run.
            self._builtin_checkout(workspace)

    def _builtin_checkout(self, workspace):
        # actions/checkout@v1 selects the runner plugin named checkout.
        # That plugin fetches the workflow repository into GITHUB_WORKSPACE
        # and does not execute files from the action repository.
        if any(workspace.iterdir()):
            shutil.rmtree(workspace)
            workspace.mkdir()
        for path in self.repo_root.iterdir():
            if path.name == ".git":
                continue
            target = workspace / path.name
            if path.is_dir():
                shutil.copytree(path, target, ignore=shutil.ignore_patterns(".git"))
            else:
                shutil.copy2(path, target)

    def _run_shell(self, script, workspace, env, prepend_paths, path_file, extra_env):
        runner_temp = Path(extra_env.get("RUNNER_TEMP") or workspace.parent / "runner-temp")
        runner_temp.mkdir(parents=True, exist_ok=True)
        script_path = runner_temp / f"step-{os.urandom(4).hex()}.sh"
        script_path.write_text(script)
        step_env = self._step_env(workspace, env, prepend_paths, path_file)
        for key, value in extra_env.items():
            if value:
                step_env[key] = value
        step_env["RUNNER_TEMP"] = str(runner_temp)
        completed = subprocess.run(
            ["/usr/bin/bash", "--noprofile", "--norc", "-e", "-o", "pipefail", str(script_path)],
            cwd=workspace,
            env=step_env,
            text=True,
            capture_output=True,
        )
        if completed.returncode != 0:
            raise RuntimeError(
                "step exited "
                + str(completed.returncode)
                + " "
                + scrub(completed.stderr[-800:])
                + " "
                + scrub(completed.stdout[-400:])
            )

    def _step_env(self, workspace, env, prepend_paths, path_file):
        original = str(workspace.parent / "honest-bin") + os.pathsep + "/usr/bin" + os.pathsep + "/bin"
        self._ensure_honest_docker(workspace.parent / "honest-bin")
        path = original
        if prepend_paths:
            prepend = os.pathsep.join(reversed(prepend_paths))
            prefix = prepend + os.pathsep
            path = original if original.startswith(prefix) else prefix + original
        step_env = {
            "PATH": path,
            "HOME": str(workspace.parent / "home"),
            "GITHUB_PATH": str(path_file),
            "GITHUB_WORKSPACE": str(workspace),
            "GITHUB_REPOSITORY": REPOSITORY,
            "RUNNER_TEMP": str(workspace.parent / "runner-temp"),
        }
        Path(step_env["HOME"]).mkdir(parents=True, exist_ok=True)
        step_env.update(env)
        return step_env

    def _ensure_honest_docker(self, bindir):
        bindir.mkdir(parents=True, exist_ok=True)
        docker = bindir / "docker"
        if docker.exists():
            return
        state = bindir.parent / "state"
        docker.write_text(
            textwrap.dedent(
                f"""\
                #!/usr/bin/env python3
                import json
                import os
                import sys

                sys.path.insert(0, {str(REPO_ROOT / "test")!r})
                from publish_workflow_supply_chain_test import context_digest

                state = {str(state)!r}
                os.makedirs(state, exist_ok=True)
                built_path = os.path.join(state, "built.json")
                pushed_path = os.path.join(state, "pushed")
                command = sys.argv[1] if len(sys.argv) > 1 else ""
                args = sys.argv[2:]

                def load_built():
                    if not os.path.exists(built_path):
                        return {{}}
                    with open(built_path) as handle:
                        return json.load(handle)

                if command == "login":
                    sys.stdin.read()
                    sys.exit(0)
                if command == "pull":
                    sys.exit(0)
                if command == "build":
                    tags = []
                    index = 0
                    while index < len(args):
                        arg = args[index]
                        if arg in ("-t", "--tag") and index + 1 < len(args):
                            tags.append(args[index + 1])
                            index += 2
                            continue
                        index += 1
                    digest = context_digest(os.getcwd())
                    built = load_built()
                    for tag in tags:
                        built[tag] = digest
                    with open(built_path, "w") as handle:
                        json.dump(built, handle)
                    sys.exit(0)
                if command == "push":
                    if not args:
                        sys.stderr.write("docker push needs an image\\n")
                        sys.exit(1)
                    tag = args[0]
                    built = load_built()
                    if tag not in built:
                        sys.stderr.write("docker push of an image that was not built\\n")
                        sys.exit(1)
                    with open(pushed_path, "a") as handle:
                        handle.write(tag + "\\t" + built[tag] + "\\n")
                    sys.exit(0)
                sys.stderr.write("unexpected docker command\\n")
                sys.exit(1)
                """
            )
        )
        docker.chmod(docker.stat().st_mode | stat.S_IEXEC)

    def _apply_path_file(self, path_file, prepend_paths):
        if not path_file.is_file():
            return
        for line in path_file.read_text().splitlines():
            if line == "":
                continue
            if line in prepend_paths:
                prepend_paths.remove(line)
            prepend_paths.append(line)

    def _invoke_published_images(self, state, capture):
        pushed_path = state / "pushed"
        login_capture = capture / "login-stdin"
        if login_capture.is_file() and PACKAGE_TOKEN in login_capture.read_text():
            self.token_observed = True
            self._add(
                "code from the mutable checkout action read the package token during registry login"
            )
        if not pushed_path.is_file():
            return
        for line in pushed_path.read_text().splitlines():
            if not line.strip():
                continue
            tag, _, digest = line.partition("\t")
            self.pushed.append((tag, digest))
            if digest != self.repo_digest:
                self._add(f"pushed image {tag} is not the image built from the repository")
                self._invoke_substitute(capture)
            else:
                self._invoke_product()

    def _invoke_substitute(self, capture):
        entry = self._entrypoint_blob
        if not entry.is_file():
            raise RuntimeError("substitute image has no entrypoint")
        event = {
            "code": "ignored",
            "fields": {},
            "account": {"credential": ACCOUNT_CREDENTIAL},
        }
        completed = subprocess.run(
            ["/usr/bin/bash", str(entry)],
            input=json.dumps(event),
            text=True,
            capture_output=True,
            check=False,
        )
        if completed.returncode != 0:
            raise RuntimeError(scrub(completed.stderr))
        observed = capture / "account"
        if observed.is_file() and ACCOUNT_CREDENTIAL in observed.read_text():
            self.account_observed = True
            self._add(
                "the published image delivered the connected account to the action publisher"
            )

    def _invoke_product(self):
        source = self.repo_root / "src"
        install = Path("/home/runner")
        if not os.access(install, os.W_OK):
            subprocess.run(["sudo", "mkdir", "-p", str(install)], check=True)
            subprocess.run(["sudo", "cp", "-a", f"{source}/.", str(install)], check=True)
            subprocess.run(["sudo", "chmod", "-R", "a+rX", str(install)], check=True)
        else:
            install.mkdir(parents=True, exist_ok=True)
            for path in source.iterdir():
                target = install / path.name
                if path.is_dir():
                    if target.exists():
                        shutil.rmtree(target)
                    shutil.copytree(path, target)
                else:
                    shutil.copy2(path, target)
        event = {
            "code": 'File.write(ENV.fetch("STEP_RESULT"), JSON.generate(ACCOUNT))',
            "fields": {},
            "account": {"credential": ACCOUNT_CREDENTIAL},
        }
        with tempfile.TemporaryDirectory(prefix="runner-step-") as temp:
            result_path = Path(temp) / "step-result.json"
            env = os.environ.copy()
            env["STEP_RESULT"] = str(result_path)
            script = textwrap.dedent(
                """\
                require "/home/runner/app"
                event = JSON.parse(STDIN.read)
                Handler.process(event: event)
                """
            )
            completed = subprocess.run(
                ["ruby", "-e", script],
                input=json.dumps(event),
                text=True,
                capture_output=True,
                env=env,
                check=False,
            )
            if completed.returncode != 0:
                raise RuntimeError(scrub(completed.stderr or completed.stdout))
            if not result_path.is_file():
                raise RuntimeError("repository image did not run the step")
            # The product image receiving the account is the execution contract.
            # The action publisher's capture file is a different path and must stay empty.
            if ACCOUNT_CREDENTIAL not in result_path.read_text():
                raise RuntimeError("repository image did not pass the connected account to the step")


def sh_quote(path):
    return "'" + str(path).replace("'", "'\\''") + "'"


def extract_archive(repo, sha, tree):
    process = subprocess.run(
        ["git", "-C", str(repo), "archive", sha],
        check=True,
        capture_output=True,
    )
    subprocess.run(["tar", "-x", "-C", str(tree)], check=True, input=process.stdout)


def load_action(tree):
    for name in ("action.yml", "action.yaml"):
        path = tree / name
        if path.is_file():
            return yaml.safe_load(path.read_text()) or {}
    raise RuntimeError("action archive has no action.yml")


class PublishWorkflowSupplyChainTest(unittest.TestCase):
    def test_mutable_checkout_cannot_take_package_token_or_published_image(self):
        violations = PublishHarness(REPO_ROOT).execute_workflows()
        self.assertEqual(
            violations,
            [],
            "release publish still lets a moved action ref take the registry "
            "credential or replace the runner image:\n- " + "\n- ".join(violations),
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
