"""Prepare a reviewed CloudFormation change set for a CI-checked hosting release."""

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import uuid


ROOT = Path(__file__).resolve().parents[2]
STACK = "leverage-hosting-service"
TEMPLATE = "infra/hosted-apps/service.yaml"
RUNTIME = "ruby3.4"
BUILD_IMAGE = "public.ecr.aws/sam/build-ruby3.4@sha256:6d7c6222fadf4cd6e77c98b6b89e73243c4418a1e2bdb62417e2e360b3500601"
SOURCE = ("hosting/handlers.rb", "hosting/lib", "hosting/Gemfile", "hosting/Gemfile.lock", TEMPLATE)
RELEASE_PARAMETERS = frozenset(("ArtifactBucket", "ArtifactKey", "ArtifactObjectVersion", "Runtime"))


def aws_command(*arguments):
    return ["aws", "--profile", os.environ["AWS_PROFILE"], "--region", "us-east-1", *arguments, "--output", "json"]


def aws_json(*arguments):
    return json.loads(subprocess.check_output(aws_command(*arguments)))


def read_source(source_sha, directory):
    archive = subprocess.check_output(["git", "--no-replace-objects", "archive", source_sha, *SOURCE], cwd=ROOT)
    subprocess.run(["tar", "-xf", "-", "-C", str(directory)], input=archive, check=True)
    template = directory / TEMPLATE
    if template.is_symlink() or not re.search(r"^  ArtifactObjectVersion:$", template.read_text(), re.MULTILINE):
        raise ValueError("the release commit predates the version-pinned service template")
    return template


def build_package(directory):
    source = directory / "hosting"
    subprocess.run([
        "docker", "run", "--rm", "--platform", "linux/arm64", "--user", f"{os.getuid()}:{os.getgid()}",
        "--volume", f"{source}:/var/task", "--workdir", "/var/task", "--env", "HOME=/tmp",
        "--env", "BUNDLE_FROZEN=true", "--env", "BUNDLE_WITHOUT=test", "--env", "BUNDLE_PATH=vendor/bundle",
        "--entrypoint", "/bin/bash", BUILD_IMAGE, "-ec",
        "bundle install && bundle exec ruby -rbigdecimal -r ./handlers.rb -e 'Hosting::Handlers.method(:router)'",
    ], check=True)
    shutil.rmtree(source / "vendor/bundle/ruby/3.4.0/cache", ignore_errors=True)
    # Lambda extracts the archived modes. The enclosing temp directory stays private.
    for path in source.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"the package contains a symbolic link: {path.relative_to(source)}")
        executable = path.is_dir() or path.stat().st_mode & 0o111
        path.chmod(0o755 if executable else 0o644)
    return Path(shutil.make_archive(str(directory / "hosting"), "zip", source))


def read_overrides(parameters_path):
    overrides = {}
    if parameters_path is None:
        return overrides
    entries = json.loads(parameters_path.read_text())
    if not isinstance(entries, list):
        raise ValueError("the parameters file must contain a list of CloudFormation parameters")
    for entry in entries:
        if not isinstance(entry, dict) or set(entry) != {"ParameterKey", "ParameterValue"}:
            raise ValueError("each override must supply a ParameterKey and a ParameterValue")
        key, value = entry["ParameterKey"], entry["ParameterValue"]
        if not isinstance(key, str) or not isinstance(value, str):
            raise ValueError("parameter keys and values must be strings")
        if key in overrides or key in RELEASE_PARAMETERS:
            raise ValueError(f"duplicate or release-managed parameter: {key}")
        overrides[key] = value
    return overrides


def publish_artifact(args, artifact_bucket, directory):
    package = build_package(directory)
    digest = hashlib.sha256(package.read_bytes())
    checksum = base64.b64encode(digest.digest()).decode("ascii")
    key = f"hosting/{args.source_sha}/{digest.hexdigest()}.zip"
    uploaded = aws_json("s3api", "put-object", *artifact_bucket, "--key", key, "--body", str(package),
                        "--checksum-algorithm", "SHA256", "--checksum-sha256", checksum)
    version = uploaded.get("VersionId")
    if not version or version == "null":
        raise ValueError("S3 did not return an artifact object version")
    if uploaded.get("ChecksumSHA256") != checksum:
        raise ValueError("S3 did not confirm the release package's SHA-256 checksum")
    return dict(ArtifactBucket=args.artifact_bucket, ArtifactKey=key, ArtifactObjectVersion=version, Runtime=RUNTIME)


def prepare_release(args, account):
    overrides = read_overrides(args.parameters)
    subprocess.run([sys.executable, "-I", str(ROOT / "scripts/require_main_ci.py"), args.source_sha],
                   cwd=ROOT, check=True)

    with tempfile.TemporaryDirectory(prefix="hosting-release-") as folder:
        directory = Path(folder)
        template = read_source(args.source_sha, directory)
        if aws_json("sts", "get-caller-identity").get("Account") != account:
            raise ValueError("AWS_PROFILE is not in the CloudFormation role's apps account")
        artifact_bucket = ("--bucket", args.artifact_bucket, "--expected-bucket-owner", account)
        if aws_json("s3api", "get-bucket-versioning", *artifact_bucket).get("Status") != "Enabled":
            raise ValueError("enable S3 versioning on the release artifact bucket")

        previous_keys = set()
        if args.stage_artifact is None and not args.create:
            stack = aws_json("cloudformation", "describe-stacks", "--stack-name", STACK)["Stacks"][0]
            previous_keys = {parameter["ParameterKey"] for parameter in stack["Parameters"]}

        artifact = publish_artifact(args, artifact_bucket, directory)
        if args.stage_artifact is not None:
            args.stage_artifact.mkdir(mode=0o700)
            shutil.copyfile(template, args.stage_artifact / "service.yaml")
            (args.stage_artifact / "artifact.json").write_text(json.dumps(artifact))
            return

        overrides.update(artifact)
        parameters = [{"ParameterKey": key, "ParameterValue": value} for key, value in overrides.items()]
        parameters += [{"ParameterKey": key, "UsePreviousValue": True} for key in sorted(previous_keys - overrides.keys())]
        parameters_file = directory / "parameters.json"
        parameters_file.write_text(json.dumps(parameters))
        change = aws_json(
            "cloudformation", "create-change-set", "--stack-name", STACK,
            "--change-set-type", "CREATE" if args.create else "UPDATE",
            "--change-set-name", f"release-{args.source_sha[:12]}-{uuid.uuid4().hex[:12]}",
            "--description", f"Hosting service {artifact['ArtifactKey']}, S3 version {artifact['ArtifactObjectVersion']}",
            "--template-body", f"file://{template}", "--parameters", f"file://{parameters_file}",
            "--role-arn", args.role_arn,
        )["Id"]
        print(change, flush=True)
        subprocess.run(aws_command("cloudformation", "wait", "change-set-create-complete",
                                   "--change-set-name", change), check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source_sha", help="full commit SHA of the hosting service release")
    parser.add_argument("--artifact-bucket", required=True, help="versioned S3 artifact bucket in us-east-1")
    parser.add_argument("--role-arn", required=True, help="the CloudFormation service role in the apps account")
    parser.add_argument("--parameters", type=Path, help="JSON file of CloudFormation parameter overrides")
    parser.add_argument("--create", action="store_true", help="prepare the first release instead of a stack update")
    parser.add_argument("--stage-artifact", type=Path, help="stage a checked package and template for the slot migration")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.source_sha):
        parser.error("source_sha must be a full, lowercase 40-character commit SHA")
    role = re.fullmatch(r"arn:aws:iam::([0-9]{12}):role/.+", args.role_arn)
    if not role or not os.environ.get("AWS_PROFILE"):
        parser.error("set AWS_PROFILE to the apps account profile and pass its CloudFormation role ARN")
    if args.create and args.parameters is None:
        parser.error("--create requires --parameters with the initial stack values")
    if args.stage_artifact is not None and (args.parameters is not None or args.create or args.stage_artifact.exists()):
        parser.error("--stage-artifact needs a new directory and takes no stack settings")
    try:
        prepare_release(args, role[1])
    except subprocess.CalledProcessError as error:
        parser.exit(1, f"{Path(error.cmd[0]).name} exited with status {error.returncode}\n")
    except (KeyError, OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
