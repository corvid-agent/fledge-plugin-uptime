# fledge-plugin-uptime

Check HTTP endpoint availability and response times.

## Install

```bash
fledge plugins install corvid-agent/fledge-plugin-uptime
```

## Usage

```bash
fledge uptime <command> <URL> [options]
```

## Commands

| Command | Description |
|---------|-------------|
| `check <URL> [--expect <CODE>]` | Check if a URL is up and measure response time. Optionally assert an expected status code. |
| `multi <URL1> <URL2> [URL3...]` | Check multiple URLs at once with a summary table |
| `headers <URL>` | Show response headers for a URL |

URLs without a scheme default to `https://`.

## Examples

```bash
fledge uptime check example.com
fledge uptime check https://api.github.com --expect 200
fledge uptime multi example.com github.com gitlab.com
fledge uptime headers example.com
```

## License

MIT
