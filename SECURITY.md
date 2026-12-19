# Security Policy

## Supported Versions

Security fixes are provided for the latest minor release series on supported Ruby runtimes (`>= 3.3`, Linux and macOS):

| Version | Supported |
| --- | --- |
| `0.1.x` / `main` | Yes |
| `< 0.1.0` | No |

## Reporting a Vulnerability

If you discover a security vulnerability in `hurui`, please do **not** open a public GitHub issue or pull request.

Instead, report it privately via GitHub Security Advisories:
`https://github.com/koheitakahashi/hurui/security/advisories/new`

Please include:
- A clear description of the vulnerability and its potential impact.
- Minimal reproduction steps, configuration (`.hurui.yml`), or sample input.
- Your environment details (OS, Ruby version, `hurui` version, and relevant gem versions such as `prism` or `rspec-core`).

## Response Timeline

- **Acknowledgment**: Within 3 business days of receiving a report.
- **Triage & Assessment**: Initial severity assessment and reproduction confirmation within 7 business days.
- **Remediation & Disclosure**: We will coordinate a patch release and public advisory disclosure once a fix is verified.

## Scope Notes

`hurui` intentionally mutates target Ruby source files in memory and executes the host project's RSpec test suite during local development and CI runs. Examples of in-scope security issues include:
- Arbitrary command or code execution outside the intended test-suite execution context (e.g., unsafe CLI/Git/YAML/plugin argument handling).
- Path traversal or unsafe file writes in incremental cache storage or file-based reporters.
- Cross-site scripting (XSS) or unsafe escaping in the HTML reporter output.
- Supply-chain or workflow security vulnerabilities in the repository's CI/release automation.
