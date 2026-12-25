<h1 align="center">Battistics</h1>

<p align="center">Monitor your Mac’s battery. Keep it awake from your iPhone.</p>

<p align="center">
  <a href="https://github.com/doguyilmaz/battistics/releases/latest"><b>Download for Mac</b></a> &nbsp;·&nbsp;
  <a href="https://apps.apple.com/app/id6827062128"><b>iPhone app</b></a>
</p>

<p align="center">
  <img src="docs/battistics.png" alt="MacBook battery health and cycle count in Battistics alongside Keep Awake controls on iPhone">
</p>

<p align="center">
  <a href="https://battistics.doguyilmaz.com">Interactive demo</a> &nbsp;·&nbsp;
  <a href="https://battistics.doguyilmaz.com/docs/">Documentation</a>
</p>

## Need another 30 minutes?

Let a download finish with the lid closed. Add time or stop Keep Awake right from your iPhone’s Lock Screen.

<p align="center">
  <img src="site/src/assets/shots/live-activity.png" width="460" alt="Lock Screen Live Activity with the Mac battery level, countdown, Add 30 minutes and Stop">
</p>

## Get started

Battistics is free and open source. The Mac app works on its own.

**Mac** · macOS 14 or later on Apple Silicon. [Download the DMG](https://github.com/doguyilmaz/battistics/releases/latest) or install with Homebrew.

```sh
brew install --cask \
  doguyilmaz/tap/battistics
```

**iPhone** · iOS 17 or later. Enable iPhone sharing on your Mac and sign in to iCloud with the same Apple Account on both devices. [Setup guide](https://battistics.doguyilmaz.com/docs/iphone/)

## MacBook battery monitor

Check charge, battery health, cycle count, temperature and power draw in the macOS menu bar. Track changes over a day, week, month or year. Export or import your history as CSV.

<p align="center">
  <img src="docs/popover.png" width="310" alt="Menu bar showing battery charge, health, temperature, power and the last 24 hours of charge">
</p>

- Set alerts for low battery, charging, temperature and battery health.
- Check accessory batteries, even on a desktop Mac.
- Open **Energy** to see which apps are busiest. Sampling stops when you leave the view.

<details>
<summary>Customize the menu bar icon, colors and text</summary>

![Five menu bar icon styles and appearance settings](docs/appearance.png)

</details>

[Battery readings](https://battistics.doguyilmaz.com/docs/battery/readings/) · [History](https://battistics.doguyilmaz.com/docs/battery/history/) · [Alerts](https://battistics.doguyilmaz.com/docs/battery/alerts/)

## Battistics Remote for iPhone

Check each Mac’s battery, time left and lid position. Pin a battery widget to your Home Screen or Lock Screen. Start a session with Siri, Shortcuts or Control Center. Get alerts for low battery, heat or an unexpected stop.

In Battistics on your Mac, turn on **iPhone › Show this Mac in Battistics Remote**. Remote uses your local network or Bluetooth nearby and private iCloud when you’re away. Allow **Local Network** and **Bluetooth** on both devices for nearby use. Background updates depend on iOS and connectivity.

Choose **Try a Sample Mac** on the first screen to explore before setup.

[Explore Remote](https://battistics.doguyilmaz.com/remote/) · [Connection details](docs/remote.md)

## Keep your Mac awake

Keep the display on, let it sleep while the Mac works, or keep the Mac awake with the lid closed. Pick a profile, set a timer from 15 minutes to 12 hours, or run until you turn it off.

Closed-lid mode requires one-time approval for the power helper. Enable it separately for iPhone or automation. Keep the Mac ventilated. **Session Protection** can stop a session on low battery or under thermal pressure.

[Compare modes](https://battistics.doguyilmaz.com/docs/keep-awake/modes/) · [Closed-lid setup](https://battistics.doguyilmaz.com/docs/keep-awake/closed-lid/) · [Session protection](docs/session-protection.md)

### CLI and MCP server

Turn on **Automation › Local automation**. Use **Copy Terminal setup**, paste the line into your shell profile and open a new terminal. This command keeps your Mac awake during a Swift build.

```sh
battistics run --name Build \
  -- swift build
```

Keep Awake ends when the command finishes, after 12 hours at most, or earlier if protection intervenes. Ending a session never kills the command. AI clients can start and stop named sessions through the bundled local MCP server.

[CLI reference](docs/developer-sessions.md) · [MCP setup](docs/mcp.md)

## Privacy

Battery history stays on your Mac. iPhone sharing is off by default. When on, it sends the Mac's current status and only the last 24 hours of that history. Your private iCloud database establishes trust for encrypted nearby connections. Turning sharing off closes those connections and revokes the shared credential. No developer relay, analytics or tracking.

[Privacy policy](https://battistics.doguyilmaz.com/docs/privacy/) · [Nearby connection validation](docs/nearby-handoff.md) · [Device testing](docs/remote-device-validation.md)

<details>
<summary><strong>Build and test</strong></summary>

```sh
brew install xcodegen
make run
make test
```

The MCP dependency requires Swift 6.1 or later. Run `make gen`, then open `Battistics.xcodeproj` in Xcode. Use the `BattisticsPhone` scheme with the `-demo` launch argument for sample Macs in the iOS Simulator.

After a debug build, run `scripts/test-cli.py`, `scripts/test-mcp-stdio.py` and `scripts/test-automation.py` (`--tour`, `--remote`) for integration checks.

The Astro and Starlight site lives in `site/`. Run `cd site && bun install && bun run dev` for local development. See [hosting and deployment](docs/hosting.md).

</details>

Both apps support English and Turkish. [Get help](https://battistics.doguyilmaz.com/docs/troubleshooting/) · [Report a problem](https://github.com/doguyilmaz/battistics/issues) · [MIT license](LICENSE)
