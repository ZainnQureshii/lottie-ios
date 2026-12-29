"""Reads one test pass: which snapshots failed, how many tests ran, what else failed.

usage: analyze.py TESTS_JSON ARTIFACTS_DIR XCODEBUILD_EXIT CLASSES OUT_PREFIX
CLASSES is "all" or a comma-separated list of the test classes that must have run.
Exit 0 only when the list of failed snapshots is complete.
"""

import json
import os
import re
import sys

ENGINE_TESTS = [
    "SnapshotTests/testMainThreadRenderingEngine",
    "SnapshotTests/testCoreAnimationRenderingEngine",
    "SnapshotTests/testAutomaticRenderingEngine",
]


def failure_messages(node):
    if node.get("nodeType") == "Failure Message":
        yield node.get("name", "") + "\n" + node.get("details", "")
    for child in node.get("children", []):
        yield from failure_messages(child)


def test_cases(node):
    if node.get("nodeType") == "Test Case":
        yield node
        return
    for child in node.get("children", []):
        yield from test_cases(child)


def main(tests_json, artifacts, exit_code, classes, prefix):
    with open(tests_json, encoding="utf-8") as file:
        tree = json.load(file)

    cases = {}
    for root in tree["testNodes"]:
        for case in test_cases(root):
            cases.setdefault(case.get("nodeIdentifier", case["name"]).replace("()", ""), []).append(case)

    problems, other, results = [], [], {}
    mismatches = missing = 0
    failed = set()

    for identifier, nodes in sorted(cases.items()):
        for case in nodes:
            result = case.get("result", "unknown")
            results[result] = results.get(result, 0) + 1
            messages = list(failure_messages(case)) if result == "Failed" else []
            if result == "Failed" and not messages:
                messages = ["failed without a message"]
            for message in messages:
                if "does not match reference" in message:
                    mismatches += 1
                    # The first path is the reference, the second one is the new image.
                    path = re.search(r'/__Snapshots__/([^"\n]+)"', message)
                    if path:
                        failed.add(path.group(1))
                elif "No reference was found on disk" in message:
                    missing += 1
                else:
                    other.append((identifier, message.strip().splitlines()[0][:300]))

    # SnapshotTesting writes each image that fails to this folder, as Class/name.png.
    for folder, _, names in os.walk(artifacts):
        for name in names:
            failed.add(os.path.relpath(os.path.join(folder, name), artifacts))

    if not cases:
        problems.append("no test ran")
    if len(failed) != mismatches:
        problems.append(f"{mismatches} mismatch messages, but {len(failed)} names")

    ran = {identifier.split("/")[0] for identifier in cases}
    wanted = ["SnapshotTests"] if classes == "all" else classes.split(",")
    for name in wanted:
        if name not in ran:
            problems.append(f"{name} did not run")
    if "SnapshotTests" in wanted:
        for test in ENGINE_TESTS:
            if [case.get("result") for case in cases.get(test, [])] not in (["Passed"], ["Failed"]):
                problems.append(f"{test} did not run one time to its end")
    # A crash or a wrong simulator scale ends the loop over the samples early.
    for identifier, message in other:
        if identifier in ENGINE_TESTS:
            problems.append(f"{identifier} stopped early: {message}")

    has_failures = bool(mismatches or missing or other)
    if exit_code not in (0, 65) or (exit_code == 65) != has_failures:
        problems.append(f"xcodebuild exit {exit_code} does not agree with the result bundle")

    with open(prefix + "-failed.txt", "w", encoding="utf-8") as file:
        file.writelines(name + "\n" for name in sorted(failed))
    with open(prefix + "-other.txt", "w", encoding="utf-8") as file:
        file.writelines(f"{identifier}\t{message}\n" for identifier, message in other)
    with open(prefix + "-counts.txt", "w", encoding="utf-8") as file:
        file.write(f"tests {sum(results.values())}\n")
        file.writelines(f"{name} {count}\n" for name, count in sorted(results.items()))
        file.write(f"snapshot mismatches {mismatches}\nsnapshots without a reference {missing}\n")

    for problem in problems:
        print(f"PROBLEM: {problem}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]))
