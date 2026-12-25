# BookStack CI Validation Report

## Overview

The CI pipeline validates BookStack functionality, code quality,
dependency security, container security, database migrations,
infrastructure reliability and frontend production asset builds.

## Verified Test Execution

| Metric | PHPUnit | Jest | Total |
|---|---:|---:|---:|
| Discovered tests | 1724 | 907 | 2631 |
| Passed tests | 1723 | 906 | 2629 |
| Failed tests | 1 | 0 | 1 |
| Skipped tests | 0 | 1 | 1 |

These counts represent the last complete local test execution audit.
All 1724 discovered PHPUnit cases were accounted for.
All 52 discovered Jest test suites passed.

## Known Advisory Findings

### Language Dropdown Completeness

Test:
Tests\LanguageTest::test_locales_all_have_language_dropdown_entry

The language directories bn, is, ka, ku, sq and tk exist,
but do not have corresponding language dropdown entries.

The language test remains executable and its failure is reported
as advisory. Environment initialization and other CI failures
must remain blocking.

No translation files or language test assertions were removed.

### Intentional Upstream Frontend Skip

File:
resources/js/wysiwyg/lexical/selection/__tests__/unit/LexicalSelectionHelpers.test.ts

Test:
can insert a linebreak node before an inline element node

The test was originally imported with test.skip() in commit 22d078b47
on September 18, 2024.

It references Lexical issue #5109 regarding child-node insertion
inside an ElementNode.

Reference:
https://github.com/facebook/lexical/issues/5109

The original skipped status is preserved. Our CI implementation
does not introduce this exclusion or modify the test assertion.

### Intermittent Authentication Timing Test

Test:
test_failed_login_attempt_has_noise_added_and_have_similar_times_between_known_and_unknown_users

The test compares average failed-login response times between
existing and unknown users, using 25 requests for each category.

The expected average difference is below 25 milliseconds.

BookStack introduces a randomized delay between 0 and 250 milliseconds.
Randomized delay, sample-size limitations and execution-environment
variability may contribute to intermittent failures.

The exact root cause of all observed failures is not established.

GitHub Actions workflow #24 initially failed this test.
Workflow #25 passed, and workflow #24 subsequently passed when rerun.

Evidence:
https://github.com/BandiSreesaicharan/Bookstack-Testing-V2/actions/runs/51586477614

The test remains blocking. No authentication logic, timing thresholds,
or security assertions have been weakened.

### Moderate JavaScript Dependency Findings

The latest locally observed npm installation audit reported
18 moderate-severity vulnerability findings.

These findings must remain documented and periodically reviewed.
The existing high/critical JavaScript dependency security gate
is retained.

No forced dependency upgrades are performed merely to suppress
audit results.

## CI Merge Policy

- All changes must be submitted through pull requests.
- Direct pushes and force pushes to main must be prevented.
- At least one independent approving review is required.
- Required CI status checks must pass before merging.
- Failed blocking checks must be investigated and corrected.
- Existing branch protection rules must not be bypassed.
- Advisory findings must remain visible and documented.
- Security and test reports must be retained as workflow artifacts.

## Scope

Application CI validation is complete for the currently discovered
test suites and configured quality and security gates.

Production container delivery, deployment smoke testing,
backup restoration and deployment rollback validation are
separate deployment-stage requirements.

