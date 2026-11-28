# macstats

Ultra-light macOS menu bar CPU / memory monitor. Two pills: CPU % (green/yellow/red by load) and memory % (tinted by system memory pressure). Click for a breakdown: user/system CPU, load average, app/wired/compressed/cached memory, swap.

- Public Mach/sysctl APIs only; samples every 2 s, pauses while the display sleeps.
- Memory pressure is event-driven (no polling).

## Build

```sh
./build.sh && open macstats.app
```

Requires Xcode command line tools, macOS 13+.
