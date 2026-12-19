# Security policy

## Supported versions

Security fixes are provided for the latest minor release series on supported Ruby runtimes (`>= 3.3` on Linux and macOS):

| Version | Supported |
| --- | --- |
| `0.1.x` and `main` | Yes |
| `< 0.1.0` | No |

## Reporting a vulnerability

Do not open a public GitHub issue or pull request for a security vulnerability in `hurui`.

Report vulnerabilities privately through GitHub Security Advisories at `https://github.com/koheitakahashi/hurui/security/advisories/new`.

Include the following details in your report:

- A description of the vulnerability and its potential impact.
- Minimal reproduction steps, `.hurui.yml` configuration, or sample input.
- Environment details including OS, Ruby version, `hurui` version, and relevant gem versions such as `prism` or `rspec-core`.

## Response timeline

- **Acknowledgment.** Within 3 business days of receiving a report.
- **Triage and assessment.** Initial severity assessment and reproduction confirmation within 7 business days.
- **Remediation and disclosure.** We coordinate a patch release and public advisory disclosure once a fix is verified.

## Scope notes

`hurui` mutates target Ruby source files in memory and executes the host project's RSpec test suite during local development and CI runs. Examples of in-scope security issues:

- Arbitrary command or code execution outside the intended test-suite execution context, such as unsafe CLI, Git, YAML, or plugin argument handling.
- Path traversal or unsafe file writes in incremental cache storage or file-based reporters.
- Cross-site scripting (XSS) or unsafe escaping in the HTML reporter output.
- Supply-chain or workflow security vulnerabilities in the repository's CI or release automation.
